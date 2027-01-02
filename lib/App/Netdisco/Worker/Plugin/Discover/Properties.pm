package App::Netdisco::Worker::Plugin::Discover::Properties;

use Dancer ':syntax';
use App::Netdisco::Worker::Plugin;
use aliased 'App::Netdisco::Worker::Status';

use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::Permission qw/acl_matches acl_matches_only/;
use App::Netdisco::Util::FastResolver 'hostnames_resolve_async';
use App::Netdisco::Util::Device qw/get_device is_discoverable has_address/;
use App::Netdisco::Util::DNS 'hostname_from_ip';
use App::Netdisco::Util::SNMP qw/snmp_comm_reindex snmp_vrf_reindex get_mibdirs_shortnames walk_mark
  incomplete_walks incomplete_walks_for incomplete_walk_message incomplete_walk_level/;
use App::Netdisco::Util::VRF
  qw/vrf_collection_enabled vrf_instances_for vrf_skip_test netdisco_vrf each_vrf_instance/;
use App::Netdisco::Util::L3Domain qw/recompute_l3_domains l3_domain_recompute_needed/;
use App::Netdisco::Util::Web 'sort_port';
use App::Netdisco::Util::SNMPText qw/decode_snmp_text decode_text_with/;

use Dancer::Plugin::DBIC 'schema';
use Scope::Guard 'guard';
use Try::Tiny;
use NetAddr::IP::Lite ':lower';
use Storable 'dclone';
use List::MoreUtils ();
use JSON::PP ();
use Path::Class qw/file dir/;
use Encode;

# allowed difference between snmpEngineTime and sysUpTime, in TimeTicks
use constant ENGINE_TIME_SKEW => 100 * 86400;

# how far ifLastChange can be ahead of sysUpTime without a wrap, in TimeTicks,
# as the two counters can start at different times
use constant LASTCHANGE_SKEW => 100 * 180;

register_worker({ phase => 'early', driver => 'snmp',
    title => 'basic device details (and creation)'}, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  my $snmp = App::Netdisco::Transport::SNMP->reader_for($device)
    or return Status->defer("discover failed: could not SNMP connect to $device");

  # for field_protection
  my $orig_device = { $device->get_columns };

  # VTP Management Domain -- assume only one.
  my $vtpdomains = $snmp->vtp_d_name;
  if (defined $vtpdomains and scalar values %$vtpdomains) {
      $device->set_column( vtp_domain => (values %$vtpdomains)[-1] );
  }
  my $vtpmodes = $snmp->vtp_d_mode;
  if (defined $vtpmodes and scalar values %$vtpmodes) {
      $device->set_column( vtp_mode => (values %$vtpmodes)[-1] );
  }

  my $now = vars->{'timestamp'};
  my $hostname = hostname_from_ip($device->ip);
  $device->set_column( dns => $hostname ) if $hostname;

  _set_raw_properties($snmp, $device);

  my @text_properties = qw/
    description name
    ps1_type ps2_type
    fan
    os os_ver
  /;

  my %trimmed_text_properties = (
    qw( model    model
        serial   serial
        serial1  chassis_id
        contact  contact
        location location
    ),
  );

  $device->set_column( num_ports  => ($snmp->ports || 0) );
  $device->set_column( snmp_class => $snmp->class );
  $device->set_column( snmp_engineid => unpack('H*', ($snmp->snmpEngineID || '')) );

  $device->set_column( last_discover => \$now );

  my $enterprises_mib = qr/(?:\.?1.3.6.1.4.1|enterprises)\.\d+/;
  my $try_vendor =
    ($snmp->id and $snmp->id =~ m/^${enterprises_mib}/) ? $snmp->id
    : ($device->model and $device->model =~ m/^${enterprises_mib}/) ? $device->model
    : undef;
  $try_vendor =~ s/^(?:\.?1.3.6.1.4.1|enterprises)// if $try_vendor;

  # fix up unknown vendor (enterprise number -> organization)
  my $vendor_from_enterprise = 0;
  if ((not $device->vendor or $device->vendor eq 'unknown'
        or $device->vendor =~ m/^${enterprises_mib}/)
      and $try_vendor and $try_vendor =~ m/^\.(\d+)/) {

      my $number = $1;
      debug sprintf ' searching for Enterprise Number "%s"', $number;
      my $ent = schema('netdisco')->resultset('Enterprise')->find($number);
      if ($ent) {
          debug sprintf ' ... found Enterprise "%s"', $ent->organization;
          $device->set_column( vendor => $ent->organization );
          $vendor_from_enterprise = 1;
      }
  }

  # decoded only now, so snmp_charset ACLs such as vendor: and os: see this
  # discover's values, and the fix-ups' database values are not re-decoded
  foreach my $property (@text_properties) {
      $device->set_column( $property =>
        _device_text_value($snmp, $property, $device) );
  }
  my $serial_error = undef;
  foreach my $property (keys %trimmed_text_properties) {
      $snmp->error if $property eq 'serial'; # clears it
      $device->set_column( $trimmed_text_properties{$property} =>
        _device_text_value($snmp, $property, $device, 'trim') );
      $serial_error = $snmp->error if $property eq 'serial';
  }
  $device->set_column( vendor => _device_text_value($snmp, 'vendor', $device) )
    unless $vendor_from_enterprise;

  # fix up model using products OID cache
  if ((not $device->model or $device->model eq 'unknown'
        or $device->model =~ m/(?:product|enterprise|1\.3\.6\.1)/i)
      and $try_vendor) {

      my $oid = '.1.3.6.1.4.1' . $try_vendor;
      debug sprintf ' searching for Product ID "%s"', ('enterprises' . $try_vendor);
      my $object = schema('netdisco')->resultset('Product')->find($oid);
      if ($object) {
          debug sprintf ' ...found Product "%s" (replaced "%s")',
            $object->leaf, ($device->model || '');
          $device->set_column( model => $object->leaf );
      }
      else {
          debug '  also searching netdisco-mibs...';
          my $file = file((setting('mibhome') || dir(($ENV{NETDISCO_HOME} || $ENV{HOME}), 'netdisco-mibs')),
            'EXTRAS', 'reports', 'all_leafs_only');
          (my $target = $try_vendor) =~ s/^\.//;
          if (my @leafs = _leafs_from_report($file, $target)) {
              my $leaf = join "\n", @leafs;
              debug sprintf '  ...found Product "%s" (replaced "%s")',
                $leaf, ($device->model || '');
              $device->set_column( model => $leaf );
          }
      }
  }

  # remove superfluous vendor names from model names
  if ($device->model) {
      my @extravendors = qw/jnxProduct jnxProductName/;
      my @vendors = sort {length($b) <=> length($a)} (@extravendors, @{ get_mibdirs_shortnames() });
      my $vend_pat = '^(?:' . join('|', @vendors) . ')';
      my $vend_re = qr/$vend_pat/;

      (my $model = $device->model) =~ s/$vend_re//i;
      if ($model and $model ne $device->model) {
          debug sprintf ' fixing Product Name to be "%s" (was "%s")',
            $model, $device->model;
          $device->set_column( model => $model );
      }
  }

  # without its layers, arpnip and macsuck refuse the device
  if ($device->in_storage and not length($device->layers // '')
      and length($orig_device->{layers} // '')
      and _looks_like_the_same_device($device, $orig_device)) {
      debug sprintf ' [%s] device - did not return its layers, keeping %s',
        $device->ip, $orig_device->{layers};
      $device->set_column( layers => $orig_device->{layers} );
  }

  # protection for failed SNMP gather
  my $serial_kept = 0;
  if (setting('enable_field_protection') and not $device->is_pseudo) {
      my $category = ($device->in_storage ? 'device' : 'new_device');
      my $protect = setting('field_protection')->{$category} || {};

      my %dirty = $device->get_dirty_columns;
      my $ip = $device->ip;
      foreach my $field (keys %$protect) {
          next if $device->in_storage and !exists $dirty{$field}; # field didn't change
          next unless acl_matches_only($device, $protect->{$field});

          if ($field eq 'snmp_class') { # reject SNMP::Info (it would not be empty)
              return $job->cancel("discover cancelled: $ip returned unwanted class SNMP::Info")
                if $dirty{$field} eq 'SNMP::Info';
          }
          else {
              if (not $device->in_storage) { # new
                  return $job->cancel("discover cancelled: $ip failed to return valid $field")
                    if !defined $dirty{$field} or not length $dirty{$field};
              }
              elsif ($device->in_storage
                     and ($orig_device->{$field} or length $orig_device->{$field})) { # existing
                  if ($field eq 'serial' and not length($dirty{$field} // '')
                      and _has_no_serial_now($snmp, $serial_error, $device, $orig_device)) {
                      debug sprintf ' [%s] device - returned no serial number, keeping %s',
                        $ip, $orig_device->{$field};
                      $device->set_column( serial => $orig_device->{$field} );
                      $serial_kept = 1;
                      next;
                  }
                  return $job->cancel("rediscover cancelled: $ip failed to return valid $field")
                    if !defined $dirty{$field} or ($orig_device->{$field} and not $dirty{$field});
              }
          }
      }
  }

  # check discover_no again, now that we have SNMP fields, to allow nuanced filtering
  if (not $device->is_pseudo and not is_discoverable($device)) {
      return $job->cancel("discover cancelled: not discoverable after retrieving device context");
  }

  # for existing device, filter custom_fields
  if ($device->in_storage) {
      my $coder = JSON::PP->new->utf8(0)->allow_nonref(1)->allow_unknown(1);

      # get the custom_fields
      my $fields = $coder->decode(Encode::encode('UTF-8',$device->custom_fields) || '{}');
      my %ok_fields = map {$_ => 1}
                      grep {defined}
                      map {$_->{name}}
                      @{ setting('custom_fields')->{device} || [] };

      # filter custom_fields for current valid fields
      foreach my $field (keys %ok_fields) {
          $ok_fields{$field} = exists $fields->{$field}
            ? decode_text_with($fields->{$field}, []) : undef;
      }

      # set new custom_fields
      $device->set_column( custom_fields => $coder->encode(\%ok_fields) );
  }

  # support for Hooks
  vars->{'hook_data'} = { $device->get_columns };
  delete vars->{'hook_data'}->{'snmp_comm'}; # for privacy

  # support for new_device Hook
  vars->{'new_device'} = 1 if not $device->in_storage;

  # support for updated_device Hook - detect meaningful DEVICE-LEVEL changes
  {
    my $ignore = (setting('updated_device_hook_ignored_fields') || {})->{'device'} || [];
    my %ignore_field = map {($_ => 1)} @$ignore;
    my %dirty = $device->get_dirty_columns;
    # DBIC's dirty flag latches true on the first set_column() that differs
    # and is never cleared by a later set_column() call, even one that lands
    # back on the original value (model/vendor are set multiple times per
    # job via the enterprise/product lookup fallbacks above) - so also
    # require the final value to actually differ from what was loaded.
    # Uses the same $orig_device lookup cache as the field_protection feature.
    my @changed = sort grep {
        not $ignore_field{$_}
        and (defined $orig_device->{$_} ? $orig_device->{$_} : '') ne
            (defined $dirty{$_}         ? $dirty{$_}         : '')
    } keys %dirty;

    if (scalar @changed) {
        vars->{'device_changed'} = 1;
        foreach my $field (@changed) {
            debug sprintf ' [%s] hooks - device field %s changed: "%s" -> "%s"',
              $device->ip, $field,
              (defined $orig_device->{$field} ? $orig_device->{$field} : ''),
              (defined $dirty{$field} ? $dirty{$field} : '');
        }
    }
  }

  # may connect to the other devices, so not while in the transaction. a kept
  # serial can be in use by another device now, so it does not identify this one
  my @duplicates = ($serial_kept ? () : _duplicates_of($device));

  schema('netdisco')->txn_do(sub {
    if (scalar @duplicates) {
        # and keep where its nodes were seen, as with a device deleted by hand
        schema('netdisco')->resultset('Device')
          ->search({ ip => $_->ip })->delete({ archive_nodes => 1 }) for @duplicates;
        debug sprintf ' removed %s devices with the same serial number', scalar @duplicates;
    }

    my $new = ($device->in_storage ? 'existing' : 'new');
    $device->update_or_insert(undef, {for => 'update'});
    return Status->done(sprintf 'Successful discover for %s device %s', $new, $device->ip);
  });
});

# True when the device answered and has no serial number, as an Aruba Instant AP
# that is no longer the conductor. False when a read failed, or when it does not
# look like the same device, as with a class chosen from missing answers.
sub _has_no_serial_now {
  my ($snmp, $serial_error, $device, $orig_device) = @_;
  return false if scalar incomplete_walks($snmp, 0);
  return false if $serial_error and $serial_error !~ m/NOSUCH(?:OBJECT|INSTANCE)|noSuchName/;
  return _looks_like_the_same_device($device, $orig_device);
}

sub _looks_like_the_same_device {
  my ($device, $orig_device) = @_;
  return false if $device->mac and $orig_device->{mac}
    and lc $device->mac ne lc $orig_device->{mac}; # not all devices return one
  return not scalar grep { ($device->$_ // '') ne ($orig_device->{$_} // '') }
    qw/vendor model snmp_class/;
}

# Records of the device under an address that it had before. A serial number alone
# does not identify them.
sub _duplicates_of {
  my $device = shift;
  return () unless $device->serial and setting('delete_duplicate_serials');

  # with those that suit only the other device, or it would seem not to answer
  my @device_auth = grep { ($_->{driver} || 'snmp') eq 'snmp'
                           and ($_->{action} || 'discover') =~ m/^discover(?:::|$)/i }
    @{ $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH || setting('device_auth') || [] };

  # a silent device takes long to give up on, and what is left can wait
  my $tests_end = time + 60;

  my @duplicates = ();
  foreach my $other (schema('netdisco')->resultset('Device')->search({
      ip => { '!=' => $device->ip }, map {($_ => $device->$_)} qw/serial vendor model/ })->all) {

    my $reason = has_address($other, $device->ip) ? undef
      : (time > $tests_end)                       ? 'there was no time left to test it'
      : not(_can_be_tested($other, \@device_auth)) ? 'this backend cannot test it'
      : App::Netdisco::Transport::SNMP->test_connection( $other->ip, $other, \@device_auth )
                                                  ? 'it still answers' : undef;
    if ($reason) {
      info sprintf ' [%s] device - %s has the same serial number, but is kept as %s',
        $device->ip, $other->ip, $reason;
      next;
    }
    push @duplicates, $other;
  }
  return @duplicates;
}

# a device that this backend may not contact, or has no credentials for, seems
# silent whether it is there or not
sub _can_be_tested {
  my ($other, $device_auth) = @_;
  return 0 if $other->is_pseudo or not is_discoverable($other);
  return 1 if setting('get_credentials') or setting('get_community');
  return scalar grep {
    not ($_->{no} and acl_matches($other, $_->{no}))
    and (not $_->{only} or acl_matches_only($other, $_->{only}))
  } @$device_auth;
}

register_worker({ phase => 'early', driver => 'snmp',
    title => 'cancel if device canonical IP is known to another device'}, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  return unless $device->in_storage and vars->{'new_device'};

  my $db_device = get_device($device->ip);
  if ($device->ip ne $db_device->ip) {
    return schema('netdisco')->txn_do(sub {
      $device->delete;
      return $job->cancel("discover cancelled: $device already known as $db_device");
    });
  }

  return Status->info(" [$device] device - OK to continue discover (not a duplicate)");
});

register_worker({ phase => 'early', driver => 'snmp',
    title => 'cancel if no valid interfaces found; cache ports'}, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  return unless $device->in_storage;

  my $snmp = App::Netdisco::Transport::SNMP->reader_for($device)
    or return Status->defer("discover failed: could not SNMP connect to $device");

  # clear the cached uptime and get a new one
  my $dev_uptime = ($device->is_pseudo ? $snmp->uptime : $snmp->load_uptime);
  if (!defined $dev_uptime) {
      return $job->cancel("discover cancelled: $device cannot report its uptime");
  }

  my $pass = Status->info(" [$device] device - OK to continue discover (valid interfaces)");

  # cache the device ports to save hitting the database for many single rows
  vars->{'device_ports'} = { map {($_->port => $_)}
                                 $device->ports(undef, {prefetch => 'properties'})->reset->all };
  my $walk_mark = walk_mark($snmp);
  my $interfaces = $snmp->interfaces;
  vars->{'incomplete_walks'}{ $device->ip }{'interfaces'}
    = [ incomplete_walks($snmp, $walk_mark) ];

  # OK if no interfaces
  return $pass if 0 == scalar keys %$interfaces;
  # OK if any value is not the same as key
  return $pass if scalar grep {$_ ne $interfaces->{$_}} keys %$interfaces;
  # OK if any non-digit in values
  return $pass if scalar grep {$_ !~ m/^[0-9]+$/} values %$interfaces;
  # OK if no ports
  return $pass if 0 == scalar keys %{ vars->{'device_ports'} };
  # OK if any interface value is a port name
  foreach my $port (keys %{ vars->{'device_ports'} }) {
      return $pass if scalar grep {$port eq $_} values %$interfaces;
  }

  # else cancel
  return $job->cancel("discover cancelled: $device failed to return valid interfaces");
});

register_worker({ phase => 'early', driver => 'snmp',
    title => 'get device IP aliases and their subnets'}, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  return unless $device->in_storage;
  my $snmp = App::Netdisco::Transport::SNMP->reader_for($device)
    or return Status->defer("discover failed: could not SNMP connect to $device");

  my $now = vars->{'timestamp'};

  my $instances = vrf_instances_for($device, $snmp);
  return _store_aliases_per_vrf($device, $snmp, $instances, $now) if $instances;

  my $walk_mark = walk_mark($snmp);
  # one read of the VRF list, so the guard exempts the contexts that were walked
  my @vrf_list = _get_vrf_list($device, $snmp);
  my @aliases = _dedupe_aliases(_get_ipv4_aliases($device, $snmp, \@vrf_list),
    _get_ipv6_aliases($device, $snmp, \@vrf_list));

  my @incomplete = _outside_vrf_contexts(\@vrf_list,
    incomplete_walks_for($device, $snmp, $walk_mark, qw/
      vrf_name ip_index ip_table ip_netmask ipv6_index ipv6_addr ipv6_type
      ipv6_addr_prefixlength interfaces/));
  return _keep_stored_device_ips($device, @incomplete) if scalar @incomplete;

  my @subnets = List::MoreUtils::uniq grep {defined} map {$_->{subnet}} @aliases;

  debug sprintf ' resolving %d aliases with max %d outstanding requests',
      scalar @aliases, $ENV{'PERL_ANYEVENT_MAX_OUTSTANDING_DNS'};
  my $resolved_aliases = hostnames_resolve_async(\@aliases);

  # fake one aliases entry for devices not providing ip_index
  # or if we're discovering on an IP not listed in ip_index
  my $device_addr = _canonical_addr($device->ip);
  push @$resolved_aliases, { alias => $device_addr, dns => $device->dns }
    if 0 == scalar grep {$_->{alias} eq $device_addr} @aliases;

  # support for Hooks
  vars->{'hook_data'}->{'device_ips'} = $resolved_aliases;

  my @rows = map {{
    ip       => $device->ip,
    alias    => $_->{alias},
    vrf      => '',
    subnet   => $_->{subnet},
    port     => $_->{port},
    dns      => $_->{dns},
    creation => \'LOCALTIMESTAMP',
  }} @$resolved_aliases;

  my $vrfs_gone = 0;
  my $status = schema('netdisco')->txn_do(sub {
    my $rs = schema('netdisco')->resultset('DeviceIp');
    $rs->upsert(\@rows);
    my $gone = $rs->remove_unseen({ ip => $device->ip },
      [ map {{ alias => $_->{alias}, vrf => '' }} @rows ]);
    debug sprintf ' [%s] device - removed %d aliases', $device->ip, $gone;
    $vrfs_gone = _remove_vrfs_when_not_collected($device);

    schema('netdisco')->resultset('Subnet')->upsert_subnet($_, $now, '', $device->ip) for @subnets;

    return Status->info(sprintf ' [%s] aliases - added %d new aliases and %d subnets',
      $device->ip, scalar @aliases, scalar @subnets);
  });

  # removed VRFs are changed evidence, which the recompute gate must be told
  _recompute_l3_domains_after($device, $vrfs_gone) if $vrfs_gone;
  return $status;
});

# A device no longer VRF-collected (store_vrfs off, skip_vrf_devices, pseudo)
# has just lost its named-VRF addresses, so its VRFs go too, and the recompute
# then drops its inferred domain members. Manual members are kept. A device
# still collected but whose class lists no VRFs keeps the rows a CLI
# collector recorded.
sub _remove_vrfs_when_not_collected {
  my $device = shift;
  return 0 if vrf_collection_enabled($device);
  my $gone = schema('netdisco')->resultset('DeviceVrf')->remove_unseen({ ip => $device->ip }, []);
  debug sprintf ' [%s] device - removed %d VRFs, as VRFs are not collected for it', $device->ip, $gone
    if $gone;
  return $gone;
}

sub _canonical_addr {
  my $ip = NetAddr::IP::Lite->new($_[0]);
  return $ip ? $ip->addr : $_[0];
}

# the first entry for an address wins, so the sorted iteration of the callers
# decides which port and subnet are kept
sub _dedupe_aliases {
  my %seen;
  return grep { not $seen{ _canonical_addr($_->{alias}) }++ } @_;
}

# store_vrfs path: each instance SNMP::Info lists is read in its own context and
# stored under its own VRF, and one that cannot be read whole keeps its rows
sub _store_aliases_per_vrf {
  my ($device, $snmp, $instances, $now) = @_;
  # read before any switch, as update() clears SNMP::Info's cache
  my $list_complete = $snmp->vrf_instances_complete;
  my $default_interfaces = $snmp->interfaces || {};

  my @reads = _read_vrf_instances($device, $snmp, $instances, $default_interfaces);
  my @aliases = map { @{ $_->{aliases} } } grep { $_->{complete} } @reads;
  my @subnets = map { @{ $_->{subnets} } } grep { $_->{complete} } @reads;
  my %kept = map { ($_->{vrf} => 1) } grep { not $_->{complete} } @reads;
  my %stored_vrfs = map { ($_ => 1) }
    _unlisted_stored_vrfs($device, $instances, $list_complete);
  $kept{$_} = 1 for keys %stored_vrfs;

  my @kept_rows = _stored_device_ips($device, \%kept);

  my @rows = _vrf_device_ip_rows($device, \@aliases, \@kept_rows);
  my @seen = ((map {{ alias => $_->{alias}, vrf => $_->{vrf} }} @rows), @kept_rows);
  my @vrf_rows = map { _device_vrf_row($device, $_, $now) } @reads;
  my @vrf_seen = ((map {{ vrf => $_->{vrf} }} @vrf_rows),
    map {{ vrf => $_ }} sort keys %stored_vrfs, _cli_listed_vrfs($device));

  my $evidence_changed = 0;
  my $status = schema('netdisco')->txn_do(sub {
    # read before the upsert, in the transaction that replaces the rows
    my %before = _stored_vrf_evidence($device);
    $evidence_changed = _evidence_changed(\%before, \@vrf_rows, \@vrf_seen);
    my $rs = schema('netdisco')->resultset('DeviceIp');
    $rs->upsert(\@rows);
    my $gone = $rs->remove_unseen({ ip => $device->ip }, \@seen);
    debug sprintf ' [%s] device - removed %d aliases', $device->ip, $gone;

    schema('netdisco')->resultset('Subnet')
      ->upsert_subnet($_->{net}, $now, $_->{vrf}, $device->ip) for @subnets;

    my $vrfs = schema('netdisco')->resultset('DeviceVrf');
    $vrfs->upsert(\@vrf_rows);
    $vrfs->remove_unseen({ ip => $device->ip }, \@vrf_seen);

    return Status->info(sprintf ' [%s] aliases - added %d new aliases and %d subnets in %d VRFs',
      $device->ip, scalar @aliases, scalar @subnets, scalar @reads);
  });

  _recompute_l3_domains_after($device, $evidence_changed);
  return $status;
}

# VRFs a CLI collector recorded (record_cli_vrfs) are that collector's to retire
sub _cli_listed_vrfs {
  my $device = shift;
  my %hri = (result_class => 'DBIx::Class::ResultClass::HashRefInflator');
  return map { $_->{vrf} } grep { ($_->{listed_by} // '') eq 'cli' }
    $device->vrfs(undef, { columns => [qw/vrf listed_by/], %hri })->all;
}

sub _stored_vrf_evidence {
  my $device = shift;
  return _named_vrf_evidence(schema('netdisco')->resultset('DeviceVrf')
    ->search({ ip => $device->ip, vrf => { '!=' => '' } },
      { columns => [qw/vrf rt_import rt_export l3_isid/],
        result_class => 'DBIx::Class::ResultClass::HashRefInflator' })->all);
}

# Route-target sets are cleaned as the SQL key does (no NULL or empty, no
# repeats, byte order), so a set that merely came back in another order is the
# same evidence.
sub _evidence_tuple {
  my $row = shift;
  my $clean = sub { my %seen; join ',', sort grep { defined and length and not $seen{$_}++ } @{ $_[0] || [] } };
  return join "\0", $clean->($row->{rt_import}), $clean->($row->{rt_export}), $row->{l3_isid} // '';
}

sub _named_vrf_evidence {
  return map { ($_->{vrf} => _evidence_tuple($_)) } grep { length($_->{vrf} // '') } @_;
}

# the named VRFs the device will hold once the refresh commits: the stored ones
# the refresh keeps, with the rows it writes laid over them
sub _evidence_changed {
  my ($before, $written, $seen) = @_;
  my %keep = map { ($_->{vrf} => 1) } @$seen;
  my %after = (map { ($_ => $before->{$_}) } grep { $keep{$_} } keys %$before);
  %after = (%after, _named_vrf_evidence(@$written));
  return 0 if join("\n", map { "$_\t$before->{$_}" } sort keys %$before)
    eq join("\n", map { "$_\t$after{$_}" } sort keys %after);
  return 1;
}

# outside the discover transaction: the recompute is network-wide and takes its
# own lock; the rows are committed, so a failure waits for the next discover
sub _recompute_l3_domains_after {
  my ($device, $evidence_changed) = @_;
  try {
    if (l3_domain_recompute_needed(schema('netdisco'), $evidence_changed)) { recompute_l3_domains(schema('netdisco')) }
    else { debug sprintf ' [%s] device - L3 domain recompute skipped, no VRF evidence changed', $device->ip }
  }
  catch { warning sprintf ' [%s] device - L3 domain recompute failed, the next discover that finds a change retries: %s',
    $device->ip, $_ };
}

# the device's own address gets a default-table row only when no VRF holds it,
# as today's path fakes one when ip_index does not list it
sub _vrf_device_ip_rows {
  my ($device, $aliases, $kept_rows) = @_;
  my $resolved_aliases = hostnames_resolve_async([ @$aliases ]);
  my $device_addr = _canonical_addr($device->ip);
  push @$resolved_aliases, { alias => $device_addr, vrf => '', dns => $device->dns }
    if 0 == scalar grep {_canonical_addr($_->{alias}) eq $device_addr} @$aliases, @$kept_rows;
  vars->{'hook_data'}->{'device_ips'} = $resolved_aliases;

  return map {{
    ip       => $device->ip,
    alias    => $_->{alias},
    vrf      => $_->{vrf},
    subnet   => $_->{subnet},
    port     => $_->{port},
    dns      => $_->{dns},
    creation => \'LOCALTIMESTAMP',
  }} @$resolved_aliases;
}

# the instance walk is shared with arpnip; in default-first order, as the
# device_ip and subnet rows were built before it was shared
sub _read_vrf_instances {
  my ($device, $snmp, $instances, $default_interfaces) = @_;
  my $reads = each_vrf_instance($device, $snmp, $instances,
    _vrf_alias_reader($snmp, $default_interfaces), walk_methods => ['interfaces']);
  return map {
    _vrf_instance_read($device, $instances->{$_}, $reads->{ netdisco_vrf($_) })
  } ('default', sort grep { $_ ne 'default' } keys %$instances);
}

# a context's own interfaces win, as in _get_ipv4_aliases' merge; the walk
# check includes the interfaces walk, as a short one alone would null every port
sub _vrf_alias_reader {
  my ($snmp, $default_interfaces) = @_;
  return sub {
    my ($name, $instance, $switched) = @_;
    my $interfaces = $switched
      ? { %$default_interfaces, %{ $snmp->interfaces || {} } } : $default_interfaces;
    return { interfaces => $interfaces,
      addresses => ($snmp->vrf_addresses($name) || {}),
      subnets   => ($snmp->vrf_subnets($name) || {}) };
  };
}

sub _vrf_instance_read {
  my ($device, $instance, $read) = @_;
  my $vrf = netdisco_vrf($instance->{name});
  my $data = $read->{data}
    or return { instance => $instance, vrf => $vrf, complete => 0 };
  my ($addresses, $subnets) = @{$data}{qw/addresses subnets/};

  my @aliases = _dedupe_aliases(map {
    _vrf_alias($device, $addresses->{$_}, $data->{interfaces}, $vrf)
  } sort keys %$addresses);
  my @nets = List::MoreUtils::uniq grep {defined} map {
    _vrf_subnet($subnets->{$_})
  } sort keys %$subnets;

  return { instance => $instance, vrf => $vrf, complete => $read->{complete},
    aliases => \@aliases, subnets => [ map {{ net => $_, vrf => $vrf }} @nets ] };
}

# the same addresses are left out as by _get_ipv4_aliases and _get_ipv6_aliases
sub _vrf_address_ignored {
  my ($ip, $is_v6) = @_;
  return 1 if $ip->addr eq '0.0.0.0' or $ip->addr eq '0:0:0:0:0:0:0:0';
  return 1 if acl_matches($ip, 'group:__LOOPBACK_ADDRESSES__');
  return 1 if not $is_v6 and setting('ignore_private_nets') and $ip->is_rfc1918;
  return 1 if $is_v6 and acl_matches($ip, 'group:__LOCAL_ADDRESSES__');
  return 0;
}

sub _vrf_alias {
  my ($device, $entry, $interfaces, $vrf) = @_;
  my $ip = NetAddr::IP::Lite->new($entry->{ip} // '') or return;
  return if _vrf_address_ignored($ip, ($entry->{ip} =~ m/:/));
  my $addr = $ip->addr;
  my $subnet = $entry->{prefix_len}
    ? NetAddr::IP::Lite->new($addr .'/'. $entry->{prefix_len})->network->cidr
    : undef;

  debug sprintf ' [%s] device - aliased as %s in VRF "%s"', $device->ip, $addr, $vrf;
  return { alias => $addr, vrf => $vrf, subnet => $subnet, dns => undef,
    port => (defined $entry->{ifindex} ? $interfaces->{ $entry->{ifindex} } : undef) };
}

sub _vrf_subnet {
  my $entry = shift;
  return unless defined $entry->{prefix} and defined $entry->{len};
  my $net = NetAddr::IP::Lite->new($entry->{prefix} .'/'. $entry->{len}) or return;
  return if _vrf_address_ignored($net, ($entry->{prefix} =~ m/:/));
  return $net->network->cidr;
}

# a short instance list may leave out a VRF the device still has, so its
# stored rows stand; a skipped VRF is retired all the same
sub _unlisted_stored_vrfs {
  my ($device, $instances, $list_complete) = @_;
  return () if $list_complete;
  my %listed = map { (netdisco_vrf($_) => 1) } keys %$instances;
  my %hri = (result_class => 'DBIx::Class::ResultClass::HashRefInflator');
  my @stored = ((map { $_->{vrf} } $device->vrfs(undef, { columns => ['vrf'], %hri })->all),
    (map { $_->{vrf} } $device->device_ips(undef, { columns => ['vrf'], distinct => 1, %hri })->all));
  my $skipped = vrf_skip_test($device);
  return List::MoreUtils::uniq grep { not $listed{$_} and not $skipped->($_) } @stored;
}

sub _stored_device_ips {
  my ($device, $kept) = @_;
  return () unless scalar keys %$kept;
  return map {{ alias => $_->{alias}, vrf => $_->{vrf} }} grep { $kept->{ $_->{vrf} } }
    $device->device_ips(undef, { columns => [qw/alias vrf/],
      result_class => 'DBIx::Class::ResultClass::HashRefInflator' })->all;
}

my %unset_rd = map { ($_ => 1) } ('', 'None', '0:0', '<not set>');

sub _device_vrf_row {
  my ($device, $read, $now) = @_;
  my $instance = $read->{instance};
  my $rd = $instance->{rd};
  return {
    ip            => $device->ip,
    vrf           => $read->{vrf},
    kind          => $instance->{kind},
    rd            => ((defined $rd and not $unset_rd{$rd}) ? $rd : undef),
    rt_import     => [ @{ $instance->{rt_import} || [] } ],
    rt_export     => [ @{ $instance->{rt_export} || [] } ],
    l3_isid       => $instance->{l3_isid},
    listed_by     => $instance->{listed_by},
    complete      => $read->{complete},
    last_discover => \$now,
  };
}

# VRF collection is not reliable yet, so a failed VRF walk drops that VRF's
# addresses for one discover, as before, rather than freezing the device's rows.
# An absent walk means the poller's MIBs are broken wherever it ran, and
# walk_status holds only the last VRF's outcome, so absent always counts.
sub _outside_vrf_contexts {
  my ($vrf_list, @outcomes) = @_;
  # a VRF name that decodes to no context was walked in the base context
  my %vrf_context = map {($_ => 1)} grep {length} @$vrf_list;
  return grep { ($_->{reason} // '') eq 'absent'
                or (($_->{method} // '') ne 'vrf_name'
                    and not $vrf_context{ $_->{context} // '' }) } @outcomes;
}

# a walk that was cut short must not look like an emptied table, so the stored
# rows stand and the hook payload shows them rather than the partial walk
sub _keep_stored_device_ips {
  my ($device, @incomplete) = @_;
  vars->{'hook_data'}->{'device_ips'} = [ $device->device_ips(undef, {
    columns => [qw/alias subnet port dns/], order_by => 'alias',
    result_class => 'DBIx::Class::ResultClass::HashRefInflator',
  })->all ];
  my $message = incomplete_walk_message($device, 'device_ip', @incomplete);
  warning $message;
  my $level = incomplete_walk_level(@incomplete);
  return Status->$level($message);
}


# the walks that build device_port rows, plus the job-wide interfaces record
my @PORT_WALKS = qw/
  interfaces i_type i_ignore i_description i_mtu i_speed i_speed_admin i_mac
  i_up i_up_admin i_name i_duplex i_duplex_admin i_stp_state i_vlan
  i_lastchange agg_ports i_subinterfaces
/;

my @PORT_COLUMNS = qw/
  port descr up up_admin mac speed speed_admin mtu name duplex duplex_admin
  stp type vlan pvid has_subinterfaces is_master slave_of lastchange
/;

# NOTE must come after the IP Aliases gathering for ignore ACLs to work
register_worker({ phase => 'early', driver => 'snmp',
    title => 'get port details'}, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  return unless $device->in_storage;
  my $snmp = App::Netdisco::Transport::SNMP->reader_for($device)
    or return Status->defer("discover failed: could not SNMP connect to $device");

  my $walk_mark = walk_mark($snmp);
  my $interfaces     = $snmp->interfaces;
  my $i_type         = $snmp->i_type;
  my $i_ignore       = $snmp->i_ignore;
  my $i_descr        = $snmp->i_description;
  my $i_mtu          = $snmp->i_mtu;
  my $i_speed        = $snmp->i_speed;
  my $i_speed_admin  = $snmp->i_speed_admin;
  my $i_mac          = $snmp->i_mac;
  my $i_up           = $snmp->i_up;
  my $i_up_admin     = $snmp->i_up_admin;
  my $i_name         = $snmp->i_name;
  my $i_duplex       = $snmp->i_duplex;
  my $i_duplex_admin = $snmp->i_duplex_admin;
  my $i_stp_state    = $snmp->i_stp_state;
  my $i_vlan         = $snmp->i_vlan;
  my $i_lastchange   = $snmp->i_lastchange;
  my $agg_ports      = $snmp->agg_ports;
  my $i_subs         = $snmp->i_subinterfaces;

  # clear the cached uptime and get a new one
  my $dev_uptime = ($device->is_pseudo ? $snmp->uptime : $snmp->load_uptime);
  if (!defined $dev_uptime) {
      return Status->info(sprintf ' [%s] interfaces - skipped, no uptime from device',
        $device->ip);
  }

  # undef unless snmpEngineTime is present and agrees with sysUpTime
  my $engine_wraps = _engine_time_wraps($dev_uptime, $snmp->snmpEngineTime);

  # build device interfaces suitable for DBIC
  my %deviceports;
  PORT: foreach my $entry (keys %$interfaces) {
      my $port = $interfaces->{$entry};

      if (not length($port // '')) { # a port can be named 0
          debug sprintf ' [%s] interfaces - ignoring %s (no port mapping)',
            $device->ip, $entry;
          next PORT;
      }

      if (exists $i_ignore->{$entry}) {
          debug sprintf ' [%s] interfaces - ignoring %s (%s) (%s) (SNMP::Info::i_ignore)',
            $device->ip, $entry, $port, ($i_type->{$entry} || '');
          next PORT;
      }

      # create a DBIx::Class row for this port which can be used to test ACLs
      # also include the Device IP alias if we have one for L3 interfaces
      $deviceports{$port} = {
          port         => $port,
          descr        => decode_snmp_text($i_descr->{$entry}, $device, "port $port descr"),
          up           => $i_up->{$entry},
          up_admin     => $i_up_admin->{$entry},
          mac          => $i_mac->{$entry},
          speed        => $i_speed->{$entry},
          speed_admin  => $i_speed_admin->{$entry},
          mtu          => $i_mtu->{$entry},
          name         => decode_snmp_text($i_name->{$entry}, $device, "port $port name"),
          duplex       => $i_duplex->{$entry},
          duplex_admin => $i_duplex_admin->{$entry},
          stp          => $i_stp_state->{$entry},
          type         => $i_type->{$entry},
          vlan         => $i_vlan->{$entry},
          pvid         => $i_vlan->{$entry},
          has_subinterfaces => 'false',
          is_master         => 'false',
          slave_of          => undef,
      };
  }

  if (scalar @{ setting('ignore_deviceports') }) {
    my $port_map = {};

    map { push @{ $port_map->{ $_->port } }, $_ }
        grep { length($_->port // '') }
        $device->device_ips()->all;

    map { push @{ $port_map->{ $_->{port} } }, $_ }
        values %{ dclone (\%deviceports || {}) };

    foreach my $map (@{ setting('ignore_deviceports')}) {
        next unless ref {} eq ref $map;

        foreach my $key (sort keys %$map) {
            # lhs matches device, rhs matches port
            next unless $key and $map->{$key};
            next unless acl_matches($device, $key);

            foreach my $port (sort { sort_port( $a, $b) } keys %$port_map) {
                next unless acl_matches($port_map->{$port}, $map->{$key});

                debug sprintf ' [%s] interfaces - ignoring %s (config:ignore_deviceports)',
                  $device->ip, $port;
                delete $deviceports{$port};
            }
        }
    }
  }

  # protection for failed/partial SNMP port-table gather - shares config
  # shape and ACL-scoping with the leaf "protection for failed SNMP
  # gather" check on the device row (see basic device details worker
  # above), but a bad table value keeps the prior value and the job
  # continues rather than aborting: by this point in the job the device
  # row has already been committed in an earlier, separate transaction,
  # so cancelling here couldn't undo that anyway, and one bad port table
  # shouldn't discard everything else (neighbors, modules, VLANs, etc)
  # that came back fine in the same discover. Checked after
  # ignore_deviceports filtering so it only judges ports that are
  # actually about to be stored.
  if (setting('enable_field_protection') and not $device->is_pseudo) {
      my $protect = setting('field_protection')->{'device_port'} || {};

      # some platforms fall back to reporting the interface's own short or
      # long name as i_name when the real ifAlias walk comes back empty
      # (e.g. ifAlias "Gi3/0/14" on port GigabitEthernet3/0/14) - a genuine
      # human-authored description doesn't echo its own port id, so don't
      # count that as "good" ifAlias data either. Compare trailing
      # slot/subslot/port digits rather than the letter prefix, since
      # that's exact and vendor-abbreviation-proof.
      my $looks_like_own_port_id = sub {
          my ($name, $port) = @_;
          return false unless defined $name and defined $port and length $name;
          my ($nsuffix) = $name =~ m{(\d+(?:/\d+)*)$};
          my ($psuffix) = $port =~ m{(\d+(?:/\d+)*)$};
          return false unless defined $nsuffix and defined $psuffix;
          return ($nsuffix eq $psuffix and $name =~ /^[A-Za-z]/) ? true : false;
      };

      my %good_test = (
          name     => sub { my ($val, $port) = @_;
                             defined $val and length $val
                             and not $looks_like_own_port_id->($val, $port) },
          up_admin => sub { defined $_[0] and $_[0] eq 'up' },
          up       => sub { defined $_[0] and $_[0] eq 'up' },
      );
      my %label = (name => 'i_name/ifAlias', up_admin => 'i_up_admin', up => 'i_up');

      foreach my $field (keys %$protect) {
          next unless exists $good_test{$field};
          next unless acl_matches_only($device, $protect->{$field});

          my $good = $good_test{$field};
          my $old_good = scalar grep { $good->($_->$field, $_->port) }
                                     values %{ vars->{'device_ports'} };
          my $new_good = scalar grep { $good->($deviceports{$_}->{$field}, $_) }
                                     keys %deviceports;

          if ($old_good and not $new_good) {
              warning sprintf
                ' [%s] interfaces - %s walk came back with no ports "up"/set'
                .' but %d were previously - assuming failed SNMP walk, keeping existing %s',
                $device->ip, ($label{$field} || $field), $old_good, $field;

              foreach my $port (keys %deviceports) {
                  $deviceports{$port}->{$field} = vars->{'device_ports'}->{$port}->$field
                    if exists vars->{'device_ports'}->{$port}
                       and vars->{'device_ports'}->{$port}->can($field);
              }
          }
      }
  }

  # 981 must do this after filtering %deviceports to avoid weird data
  my @uptime_entries = grep { exists $deviceports{ $interfaces->{$_} // '' } }
                       sort keys %$interfaces;

  # a short walk can leave a real port without its descr or type
  my %placeholder;
  if (not incomplete_walks_for($device, $snmp, $walk_mark, qw/i_description i_type/)) {
      %placeholder = map { ($_ => 1) }
        grep { _is_placeholder_row($i_descr->{$_}, $i_type->{$_}) } @uptime_entries;
  }

  my $dev_uptime_wrapped = $engine_wraps // _lastchange_wrap_guess(
    $device, $dev_uptime, $i_lastchange, $interfaces,
    [ grep { not $placeholder{$_} } @uptime_entries ]);

  if ($dev_uptime_wrapped > 0) {
      debug sprintf ' [%s] interfaces - device uptime wrapped %d times - correcting',
        $device->ip, $dev_uptime_wrapped;
      $device->uptime( $dev_uptime + $dev_uptime_wrapped * 2**32 );
  }

  foreach my $entry (@uptime_entries) {
      my $port = $interfaces->{$entry};
      $deviceports{$port}->{lastchange} = $placeholder{$entry} ? 0
        : _wrapped_lastchange(($i_lastchange->{$entry} || 0),
            $dev_uptime, $dev_uptime_wrapped, defined $engine_wraps);
  }

  # must do this after building %deviceports so that we can set is_master
  foreach my $sidx (keys %$agg_ports) {
      my $slave  = $interfaces->{$sidx} // next;
      next unless defined $agg_ports->{$sidx}; # slave without a master?!
      my $master = $interfaces->{ $agg_ports->{$sidx} } // next;
      next unless exists $deviceports{$slave} and exists $deviceports{$master};

      $deviceports{$slave}->{slave_of} = $master;
      $deviceports{$master}->{is_master} = 'true';
  }

  # also for VLAN subinterfaces
  foreach my $pidx (keys %$i_subs) {
      my $parent = $interfaces->{$pidx} // next;
      # parent without subinterfaces?
      next unless defined $i_subs->{$pidx}
       and ref [] eq ref $i_subs->{$pidx}
       and scalar @{ $i_subs->{$pidx} }
       and exists $deviceports{$parent};

      $deviceports{$parent}->{has_subinterfaces} = 'true';
      foreach my $sidx (@{ $i_subs->{$pidx} }) {
          my $sub = $interfaces->{$sidx} // next;
          next unless exists $deviceports{$sub};
          $deviceports{$sub}->{slave_of} = $parent;
      }
  }

  my @incomplete = incomplete_walks_for($device, $snmp, $walk_mark, @PORT_WALKS);
  return _keep_stored_device_ports($device, @incomplete) if scalar @incomplete;

  # update num_ports
  $device->num_ports( scalar values %deviceports );

  # support for updated_device Hook - detect meaningful PORT-LEVEL changes
  unless (vars->{'device_changed'}) {
    my $ignore = (setting('updated_device_hook_ignored_fields') || {})->{'device_port'} || [];
    my %ignore_field = map {($_ => 1)} @$ignore;

    # boolean columns: ->hri bypasses DBIC's column handling, so an
    # existing row's true/false comes back as the driver's raw "1"/"0"
    # while our freshly built %deviceports uses the literal 'true'/'false'
    # strings - normalize both before comparing so this isn't a false positive
    my $normalize_bool = sub {
      my $val = shift;
      return (defined $val and grep {$val eq $_} qw/1 t true/) ? 1 : 0;
    };

    if (join("\0", sort {$a cmp $b} keys %{ vars->{'device_ports'} }) ne join("\0", sort keys %deviceports)) {
        vars->{'device_changed'} = 1;
        debug sprintf ' [%s] hooks - port set changed: had [%s], now [%s]',
          $device->ip, (join ', ', sort {$a cmp $b} keys %{ vars->{'device_ports'} }),
                       (join ', ', sort {$a cmp $b} keys %deviceports);
    }
    else {
        my $ports_rsrc = schema('netdisco')->resultset('DevicePort')->result_source;
        PORTDIFF: foreach my $port (sort {$a cmp $b} keys %deviceports) {
            my $old = vars->{'device_ports'}->{$port};
            my $new = $deviceports{$port};
            foreach my $field (sort {$a cmp $b} keys %$new) {
                next if $ignore_field{$field};
                my $oldval = (defined $old->$field   ? $old->$field   : '');
                my $newval = (defined $new->{$field} ? $new->{$field} : '');
                if ($ports_rsrc->column_info($field)->{'data_type'} =~ m/bool/i) {
                    $oldval = $normalize_bool->($oldval);
                    $newval = $normalize_bool->($newval);
                }
                next if $oldval eq $newval;
                vars->{'device_changed'} = 1;
                debug sprintf ' [%s] hooks - port %s field %s changed: "%s" -> "%s"',
                  $device->ip, $port, $field, $oldval, $newval;
                last PORTDIFF;
            }
        }
    }
  }

  # support for Hooks, after the port comparison, which never saw custom_fields
  foreach my $port (keys %deviceports) {
      next unless exists vars->{'device_ports'}->{$port};
      $deviceports{$port}->{custom_fields}
        = _configured_custom_fields(vars->{'device_ports'}->{$port}->custom_fields);
  }
  vars->{'hook_data'}->{'ports'} = [values %deviceports];

  my @rows = map { _device_port_row($device, $deviceports{$_}) } sort keys %deviceports;
  my @vanished = sort grep { not exists $deviceports{$_} } keys %{ vars->{'device_ports'} };

  my $status = schema('netdisco')->txn_do(sub {
    # serializes port writes for one device, in place of a table lock
    $device->result_source->resultset
      ->search({ ip => $device->ip }, { for => 'update' })->first;

    my $rs = schema('netdisco')->resultset('DevicePort');
    $rs->upsert(\@rows);
    my $gone = $rs->retire_ports($device->ip, \@vanished, 'vanished');
    debug sprintf ' [%s] interfaces - removed %d interfaces',
      $device->ip, $gone;

    # uptime and num_ports changed
    $device->update();

    return Status->info(sprintf ' [%s] interfaces - added %d new interfaces',
      $device->ip, scalar values %deviceports);
  });

  # per-port writers later in this job only write ports found in the cache
  vars->{'device_ports'} = { map {($_->port => $_)}
                                 $device->ports(undef, {prefetch => 'properties'})->reset->all };

  return $status;
});

# custom_fields, tags, remote_*, is_uplink and manual_topo are left out, so the
# upsert keeps their stored values and an insert takes the column defaults
sub _device_port_row {
  my ($device, $port) = @_;
  my %row = map {($_ => $port->{$_})} @PORT_COLUMNS;
  $row{$_} = ((defined $row{$_} and $row{$_} eq 'true') ? 1 : 0)
    for qw/has_subinterfaces is_master/;
  return { %row, ip => $device->ip, creation => \'LOCALTIMESTAMP' };
}

# the stored custom_fields JSON reduced to the configured device_port fields,
# as the hook payload has always carried them; the upsert never writes it
sub _configured_custom_fields {
  my $stored = shift;
  my $coder = JSON::PP->new->utf8(0)->allow_nonref(1)->allow_unknown(1);
  my $fields = $coder->decode(Encode::encode('UTF-8', $stored || '{}'));

  my %configured = ();
  foreach my $field (grep {defined} map {$_->{name}}
                     @{ setting('custom_fields')->{device_port} || [] }) {
      $configured{$field} = exists $fields->{$field}
        ? decode_text_with($fields->{$field}, []) : undef;
  }
  return $coder->encode(\%configured);
}

# snmpEngineTime counts seconds and does not wrap within a device's life, so
# when it agrees with sysUpTime it says how often sysUpTime has wrapped. Some
# agents start the two clocks minutes apart, so the agreement allowed is a day,
# and the count is rounded because engine time can lag just behind a wrap.
sub _engine_time_wraps {
  my ($dev_uptime, $engine_time) = @_;
  return unless defined $engine_time and $engine_time =~ m/^\d+$/;

  my $ahead = $engine_time * 100 - $dev_uptime;
  my $wraps = int( $ahead / 2**32 + 0.5 );
  return if abs($ahead - $wraps * 2**32) > ENGINE_TIME_SKEW;
  return $wraps;
}

# a row with neither ifDescr nor ifType is not a conforming interface, and some
# agents give it a garbage ifLastChange
sub _is_placeholder_row {
  my ($descr, $type) = @_;
  return (($descr // '') !~ m/\S/ and ($type // '') !~ m/\S/);
}

# without engine time, a port changed after sysUpTime is taken as one wrap
sub _lastchange_wrap_guess {
  my ($device, $dev_uptime, $i_lastchange, $interfaces, $entries) = @_;
  foreach my $entry (@$entries) {
      next unless ($i_lastchange->{$entry} || 0) > ($dev_uptime + LASTCHANGE_SKEW);
      debug sprintf ' [%s] interfaces - device uptime wrapped (%s) - correcting',
        $device->ip, $interfaces->{$entry};
      return 1;
  }
  return 0;
}

sub _wrapped_lastchange {
  my ($lc, $dev_uptime, $wraps, $engine_trusted) = @_;
  return $lc unless $lc;

  # changed just now, on a counter that is a little ahead
  return $lc + $wraps * 2**32
    if $lc > $dev_uptime and $lc <= $dev_uptime + LASTCHANGE_SKEW;

  if ($lc > $dev_uptime) {
      # RFC 2863 gives 0 for a change before the agent started
      return 0 if $engine_trusted and not $wraps;
      # a change before the latest wrap
      return $lc + ($wraps ? $wraps - 1 : 0) * 2**32;
  }

  return $lc unless $wraps;
  # ambiguous: uptime wrapped more than 5min ago but lastchange is within
  # 5min, so assume lastchange was directly after boot
  return $lc if $dev_uptime > 30000 and $lc < 30000;
  return $lc + $wraps * 2**32;
}

# a walk that was cut short must not look like vanished ports, so the stored
# rows stand, the hook payload shows them, and the port comparison is skipped
sub _keep_stored_device_ports {
  my ($device, @incomplete) = @_;
  my @ports = $device->ports(undef, {
    columns => [@PORT_COLUMNS, 'custom_fields'], order_by => 'port',
    result_class => 'DBIx::Class::ResultClass::HashRefInflator',
  })->all;

  # the same shape the walk gives: 'true'/'false' and configured fields only
  foreach my $port (@ports) {
      foreach my $column (qw/has_subinterfaces is_master/) {
          my $value = $port->{$column};
          $port->{$column} = (defined $value and grep {$value eq $_} qw/1 t true/)
            ? 'true' : 'false';
      }
      $port->{custom_fields} = _configured_custom_fields($port->{custom_fields});
  }
  vars->{'hook_data'}->{'ports'} = \@ports;

  # uptime may have been corrected above
  $device->update();

  my $message = incomplete_walk_message($device, 'device_port', @incomplete);
  warning $message;
  my $level = incomplete_walk_level(@incomplete);
  return Status->$level($message);
}

# description and name are set raw too, for the snmp_charset ACLs on a new
# device; they are decoded afterwards with the other text properties
sub _set_raw_properties {
  my ($snmp, $device) = @_;
  my @properties = qw/
    snmp_ver
    uptime
    layers mac
    ps1_status ps2_status
    slots
    vendor os model
    description name
  /;

  foreach my $property (@properties) {
      my $val = $snmp->$property;
      $val = [values %$val]->[0] if ref $val eq 'HASH';
      $val = undef if $val and $val =~ m/^HASH\(/;
      $device->set_column( $property => $val );
  }
}

# every match, because the report lists some OIDs more than once
sub _leafs_from_report {
  my ($file, $oid) = @_;
  open my $report, '<:raw', "$file" or return;

  my @leafs = ();
  while (my $line = <$report>) {
      next unless 0 == index $line, "${oid},";
      chomp $line;
      push @leafs, (split m/,/, $line, -1)[1];
  }

  return @leafs;
}

sub _device_text_value {
  my ($snmp, $method, $device, $trim) = @_;
  my $val = $snmp->$method;
  $val = [values %$val]->[0] if ref $val eq 'HASH';
  return undef if $val and $val =~ m/^HASH\(/;
  return decode_snmp_text($val, $device, $method) unless $trim;

  (my $text = decode_snmp_text(($val || ''), $device, $method)) =~ s/\s+$//;
  return $text;
}

# return a list of VRF which are OK to connect
sub _get_vrf_list {
    my ($device, $snmp) = @_;

    return () if ! $snmp->cisco_comm_indexing;

    my @ok_vrfs = ();
    my $vrf_name = $snmp->vrf_name || {};

    # sorted so an address in two VRFs keeps the same port and subnet each run
    foreach my $idx (sort keys %$vrf_name) {
        my $vrf = $vrf_name->{$idx};
        if ($vrf =~ /^\S+$/) {
            my $ctx_name = pack("C*",split(/\./,$idx));
            $ctx_name =~ s/.*[^[:print:]]+//;
            debug sprintf(' [%s] Discover VRF %s with SNMP Context %s', $device->ip, $vrf, $ctx_name);
            push (@ok_vrfs, $ctx_name);
        }
    }

    return @ok_vrfs;
}

sub _get_ipv4_aliases {
  my ($device, $snmp, $vrf_list) = @_;
  my @aliases;

  my $ip_index   = $snmp->ip_index   || {};
  my $ip_table   = $snmp->ip_table   || {};
  my $interfaces = $snmp->interfaces || {};
  my $ip_netmask = $snmp->ip_netmask || {};

  # Get IP Table per VRF if supported
  my @vrf_list = @{ $vrf_list || [ _get_vrf_list($device, $snmp) ] };
  if (scalar @vrf_list) {
    my $guard = guard { snmp_comm_reindex($snmp, $device, 0) };
    foreach my $vrf (@vrf_list) {
      snmp_vrf_reindex($snmp, $device, $vrf);
      $ip_index   = { %$ip_index,   %{$snmp->ip_index   || {}} };
      $ip_table   = { %$ip_table,   %{$snmp->ip_table   || {}} };
      $interfaces = { %$interfaces, %{$snmp->interfaces || {}} };
      $ip_netmask = { %$ip_netmask, %{$snmp->ip_netmask || {}} };
    }
  }

  # build device aliases suitable for DBIC
  foreach my $entry (sort keys %$ip_index) {
      my $ip = NetAddr::IP::Lite->new($ip_table->{$entry}) || NetAddr::IP::Lite->new($entry)
        or next;
      my $addr = $ip->addr;

      next if $addr eq '0.0.0.0';
      next if acl_matches($ip, 'group:__LOOPBACK_ADDRESSES__');
      next if setting('ignore_private_nets') and $ip->is_rfc1918;

      my $iid = $ip_index->{$entry};
      my $port = $interfaces->{$iid};
      my $subnet = $ip_netmask->{$entry}
        ? NetAddr::IP::Lite->new($addr, $ip_netmask->{$entry})->network->cidr
        : undef;

      debug sprintf ' [%s] device - aliased as %s', $device->ip, $addr;
      push @aliases, {
          alias => $addr,
          port => $port,
          subnet => $subnet,
          dns => undef,
      };
  }

  return @aliases;
}

sub _get_ipv6_aliases {
  my ($device, $snmp, $vrf_list) = @_;
  my @aliases;

  my $ipv6_index  = $snmp->ipv6_index || {};
  my $ipv6_addr   = $snmp->ipv6_addr || {};
  my $ipv6_type   = $snmp->ipv6_type || {};
  my $ipv6_pfxlen = $snmp->ipv6_addr_prefixlength || {};
  my $interfaces  = $snmp->interfaces || {};

  # Get IP Table per VRF if supported
  my @vrf_list = @{ $vrf_list || [ _get_vrf_list($device, $snmp) ] };
  if (scalar @vrf_list) {
    my $guard = guard { snmp_comm_reindex($snmp, $device, 0) };
    foreach my $vrf (@vrf_list) {
      snmp_vrf_reindex($snmp, $device, $vrf);
      $ipv6_index  = { %$ipv6_index,  %{$snmp->ipv6_index || {}} };
      $ipv6_addr   = { %$ipv6_addr,   %{$snmp->ipv6_addr || {}} };
      $ipv6_type   = { %$ipv6_type,   %{$snmp->ipv6_type || {}} };
      $ipv6_pfxlen = { %$ipv6_pfxlen, %{$snmp->ipv6_addr_prefixlength || {}} };
      $interfaces  = { %$interfaces,  %{$snmp->interfaces || {}} };
    }
  }

  # build device aliases suitable for DBIC
  foreach my $iid (sort keys %$ipv6_index) {
      next unless $ipv6_type->{$iid} and $ipv6_type->{$iid} eq 'unicast';
      my $entry = $ipv6_addr->{$iid} or next;
      my $ip = NetAddr::IP::Lite->new($entry) or next;
      my $addr = $ip->addr;

      next if $addr eq '::0';
      next if acl_matches($ip, 'group:__LOOPBACK_ADDRESSES__');

      if (acl_matches($ip, 'group:__LOCAL_ADDRESSES__')) {
        debug sprintf
          ' [%s] device - skipping alias %s as potentially not unique',
          $device->ip, $addr;
        next;
      }

      my $port   = $interfaces->{ $ipv6_index->{$iid} };
      my $subnet = $ipv6_pfxlen->{$iid}
        ? NetAddr::IP::Lite->new($addr .'/'. $ipv6_pfxlen->{$iid})->network->cidr
        : undef;

      debug sprintf ' [%s] device - aliased as %s', $device->ip, $addr;
      push @aliases, {
          alias => $addr,
          port => $port,
          subnet => $subnet,
          dns => undef,
      };
  }

  return @aliases;
}

true;
