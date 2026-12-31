package App::Netdisco::Worker::Plugin::Discover::CanonicalIP;

use Dancer ':syntax';
use App::Netdisco::Worker::Plugin;
use aliased 'App::Netdisco::Worker::Status';

use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::Permission qw/acl_matches acl_matches_only/;
use App::Netdisco::Util::DNS 'ipv4_from_hostname';
use App::Netdisco::Util::Device qw/is_discoverable has_address/;
use Dancer::Plugin::DBIC 'schema';

# is_discoverable looks up the device that has the address, and the lists may
# permit that device but not this address
sub _is_permitted {
  my ($ip, $device) = @_;
  my $target = { $device->get_columns, ip => $ip };
  return (not acl_matches($target, 'discover_no')
          and acl_matches_only($target, 'discover_only'));
}

# Why the device may not be renumbered to the address, or undef if it may. The
# address must not be in use by another device.
sub _refusal {
  my ($device, $snmp, $ip, $without_connecting) = @_;

  my @others = grep { not has_address($_, $device->ip) }
    schema('netdisco')->resultset('Device')->search({
      # (another VRF can have the same address for something else)
      'device_ips.alias' => $ip, 'device_ips.vrf' => '', 'me.ip' => { -not_in => [$device->ip, $ip] },
    }, { join => 'device_ips', distinct => 1 })->all;
  return sprintf 'it is an address of %s', $others[0]->ip if scalar @others;

  return undef if $without_connecting;
  my $found = App::Netdisco::Transport::SNMP->test_connection( $ip, $device )
    or return 'SNMP connect failed';
  foreach my $property (qw/serial snmpEngineID/) {
    # one that is missing here is a difference too
    my ($here, $there) = map { scalar($_->$property) // '' } ($snmp, $found);
    return "the device there has another $property" if $here ne $there;
  }
  return undef;
}

register_worker({ phase => 'main', driver => 'snmp' }, sub {
  my ($job, $workerconf) = @_;

  my $device = $job->device;
  return unless $device->in_storage;
  my $snmp = App::Netdisco::Transport::SNMP->reader_for($device)
    or return Status->defer("discover failed: could not SNMP connect to $device");

  my $old_ip = $device->ip;
  my $new_ip = $old_ip;
  my $revofname = ipv4_from_hostname($snmp->name);

  if (setting('reverse_sysname') and $revofname) {
    if (not _is_permitted($revofname, $device)) {
      debug sprintf ' [%s] device - cannot renumber to %s - not permitted by discover_no or discover_only',
        $old_ip, $revofname;
    }
    elsif ($revofname ne $old_ip) {
      # (nothing may answer for a device which is only a snapshot)
      my $refusal = acl_matches($revofname, 'group:__LOOPBACK_ADDRESSES__')
        ? 'it is a loopback address' : _refusal($device, $snmp, $revofname, $snmp->offline);
      if ($refusal) {
        info sprintf ' [%s] device - cannot renumber to %s - %s', $old_ip, $revofname, $refusal;
      }
      else {
        $new_ip = $revofname;
      }
    }
  }

  if (scalar @{ setting('device_identity') }) {
    my @idmaps = @{ setting('device_identity') };
    my @devips = $device->device_ips->search({ vrf => '' })->order_by('alias')->all;

    # using ALIASMAP break so that we stop after first successful renumber

    ALIASMAP: foreach my $map (@idmaps) {
      next unless ref {} eq ref $map;

      foreach my $key (sort keys %$map) {
        # lhs matches device, rhs matches device_ip
        next unless $key and $map->{$key};
        next unless acl_matches($device, $key);

        foreach my $alias (@devips) {
          next if $alias->alias eq $old_ip;
          next unless acl_matches($alias, $map->{$key});

          if (not is_discoverable( $alias->alias ) or not _is_permitted( $alias->alias, $device )) {
            debug sprintf ' [%s] device - cannot renumber to %s - not discoverable',
              $old_ip, $alias->alias;
            next;
          }

          if (my $refusal = _refusal($device, $snmp, $alias->alias)) {
            info sprintf ' [%s] device - cannot renumber to %s - %s',
              $old_ip, $alias->alias, $refusal;
            next;
          }

          $new_ip = $alias->alias;
          last ALIASMAP;
        }
      }
    }
  }

  return if $new_ip eq $old_ip;

  schema('netdisco')->txn_do(sub {
    my $existing = schema('netdisco')->resultset('Device')->search({
      ip => $new_ip, vendor => $device->vendor, serial => $device->serial,
    });

    if (vars->{'new_device'} and $existing->count) {
      $device->delete;
      return $job->cancel(
        " [$old_ip] device - cancelling fresh discover: already known as $new_ip");
    }

    if (my ($other) = grep { not has_address($_, $old_ip) } $existing->all) {
      return Status->info(sprintf
        ' [%s] device - cannot renumber to %s - in use by a device without the address %s',
        $old_ip, $new_ip, $old_ip);
    }

    # discover existing device but change IP, need to remove existing device
    $existing->delete;

    # if target device exists then this will die
    $device->renumber($new_ip)
      or die "cannot renumber to: $new_ip"; # rollback

    # is not done in renumber, but required, otherwise confusing at job end!
    schema('netdisco')->resultset('Admin')
      ->search({job => $job->id})->update({device => $new_ip}) if $job->id;

    return Status->info(sprintf ' [%s] device - changed IP to %s (%s)',
      $old_ip, $device->ip, ($device->dns || ''));
  });
});

true;
