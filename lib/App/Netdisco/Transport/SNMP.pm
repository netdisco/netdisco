package App::Netdisco::Transport::SNMP;

use Dancer qw/:syntax :script/;
use Dancer::Plugin::DBIC 'schema';

use App::Netdisco::Util::SNMP qw/get_communities get_mibdirs/;
use App::Netdisco::Util::Device 'get_device';
use App::Netdisco::Util::Permission qw/acl_matches acl_matches_only/;
use App::Netdisco::Util::Worker 'strip_bind_values';
use App::Netdisco::Util::Snapshot qw/load_cache_for_device add_snmpinfo_aliases fixup_browser_from_aliases/;

use SNMP::Info;
use Try::Tiny;
use Module::Load ();
use Scope::Guard 'guard';
use NetAddr::IP::Lite ':lower';
use List::Util qw/pairkeys pairfirst/;
use Scalar::Util qw/blessed refaddr/;
use Sys::SigAction ();

use base 'Dancer::Object::Singleton';

=head1 NAME

App::Netdisco::Transport::SNMP

=head1 DESCRIPTION

Singleton for SNMP connections. Returns cached L<SNMP::Info> instance for a
given device IP, or else undef. All methods are class methods, for example:

 my $snmp = App::Netdisco::Transport::SNMP->reader_for( ... );

=cut

__PACKAGE__->attributes(qw/ readers writers /);

sub init {
  my ( $class, $self ) = @_;
  $self->readers( {} );
  $self->writers( {} );
  return $self;
}

=head1 reader_for( $ip, $useclass? )

Given an IP address, returns an L<SNMP::Info> instance configured for and
connected to that device. The IP can be any on the device, and the management
interface will be connected to.

If the device is known to Netdisco and there is a cached SNMP community
string, that community will be tried first, and then other community strings
from the application configuration will be tried.

If C<$useclass> is provided, it will be used as the L<SNMP::Info> device
class instead of the class in the Netdisco database.

Returns C<undef> if the connection fails.

=cut

sub reader_for {
  my ($class, $ip, $useclass) = @_;
  my $device = get_device($ip) or return undef;

  my $readers = $class->instance->readers or return undef;
  return $readers->{$device->ip} if exists $readers->{$device->ip};

  debug sprintf 'snmp reader cache warm: [%s]', $device->ip;
  return ($readers->{$device->ip}
    = _snmp_connect_generic('read', $device, $useclass));
}

=head1 test_connection( $ip, $known_device?, \@device_auth? )

Similar to C<reader_for> but will use the literal IP address passed, and does
not support specifying the device class. The purpose is to test the SNMP
connectivity to the device before a renumber.

Pass the device as it is known now as C<$known_device>, so that the C<no> and
C<only> lists in C<device_auth> can be checked for its properties together with
the new address.

While a job runs, C<device_auth> holds only what suits the device of that job.
To test the connection to some other device, pass all of it as
C<\@device_auth>. What does not suit the address is left out in any case.

Attempts to have no side effect, however there will be a stored SNMP
authentication hint (tag) in the database if the connection is successful.

Returns C<undef> if the connection fails.

=cut

sub test_connection {
  my ($class, $ip, $known_device, $all_device_auth) = @_;
  my $addr = NetAddr::IP::Lite->new($ip) or return undef;

  # avoid renumbering to localhost loopbacks
  return undef if $addr->addr eq '0.0.0.0'
                  or acl_matches($addr->addr, 'group:__LOOPBACK_ADDRESSES__');

  # its properties too, for snmpforce_v* rules, but not the community in use,
  # unless this is the address where it is in use
  my $devices = schema(vars->{'tenant'})->resultset('Device');
  my %known = ($known_device ? $known_device->get_columns : ());
  delete $known{'snmp_comm'}
    unless $known_device and $known_device->ip eq $addr->addr;
  delete $known{$_} for
    grep { not $devices->result_source->has_column($_) } keys %known;
  my $device = $devices->new_result({ %known, ip => $addr->addr }) or return undef;

  my $readers = $class->instance->readers or return undef;
  return $readers->{$device->ip} if exists $readers->{$device->ip};

  # device_auth was reduced for the address that the job started with
  my $device_auth = setting('device_auth');
  my $target = { ($known_device ? $known_device->get_columns : ()), ip => $device->ip };
  my $guard = guard { set(device_auth => $device_auth) };
  set(device_auth => [ grep {
    not ($_->{no} and acl_matches($target, $_->{no}))
    and (not $_->{only} or acl_matches_only($target, $_->{only}))
  } @{ $all_device_auth || $device_auth || [] } ]);

  debug sprintf 'snmp reader cache warm: [%s]', $device->ip;
  return ($readers->{$device->ip} = _snmp_connect_generic('read', $device));
}

=head1 writer_for( $ip, $useclass? )

Same as C<reader_for> but uses the read-write community strings from the
application configuration file.

Returns C<undef> if the connection fails.

=cut

sub writer_for {
  my ($class, $ip, $useclass) = @_;
  my $device = get_device($ip) or return undef;

  return undef if $device->in_storage and $device->is_pseudo;

  my $writers = $class->instance->writers or return undef;
  return $writers->{$device->ip} if exists $writers->{$device->ip};

  debug sprintf 'snmp writer cache warm: [%s]', $device->ip;
  return ($writers->{$device->ip}
    = _snmp_connect_generic('write', $device, $useclass));
}

sub _snmp_connect_generic {
  my ($mode, $device, $useclass) = @_;
  $mode ||= 'read';

  my %snmp_args = (
    AutoSpecify => 0,
    DestHost => $device->ip,
    # the defined() allows 0 to be a settable value 
    Retries => defined(setting('snmpretries')) ? setting('snmpretries') : 2,
    Timeout => (setting('snmptimeout') || 1000000),
    NonIncreasing => (setting('nonincreasing') || 0),
    BulkWalk => ((defined setting('bulkwalk_off') && setting('bulkwalk_off'))
                 ? 0 : 1),
    BulkRepeaters => (setting('bulkwalk_repeaters') || 20),
    # pinned so a change of SNMP::Info's default cannot change what is stored
    IncompleteWalk => 'partial',
    MibDirs => [ get_mibdirs() ],
    IgnoreNetSNMPConf => 1,
    Debug => ($ENV{INFO_TRACE} || 0),
    DebugSNMP => ($ENV{SNMP_TRACE} || 0),
  );
  my $snmp_fast_connect_timeout = defined(setting('snmp_fast_connect_timeout'))
    ? setting('snmp_fast_connect_timeout') : 200000;

  # an override for RemotePort
  ($snmp_args{RemotePort}) =
    (pairkeys pairfirst { acl_matches($device, $b) }
      %{setting('snmp_remoteport') || {}}) || 161;

  # an override for bulkwalk
  $snmp_args{BulkWalk} = 0 if acl_matches($device, 'bulkwalk_no');

  # further protect against buggy Net-SNMP, and disable bulkwalk
  if ($snmp_args{BulkWalk}
      and ($SNMP::VERSION eq '5.0203' || $SNMP::VERSION eq '5.0301')) {

      warning sprintf
        "[%s] turning off BulkWalk due to buggy Net-SNMP - please upgrade!",
        $device->ip;
      $snmp_args{BulkWalk} = 0;
  }

  # support for offline cache
  my $cache = load_cache_for_device($device);
  if (scalar keys %$cache) {
      $snmp_args{Cache} = $cache;
      $snmp_args{Offline} = 1;
      # support pseudo/offline device renumber and also pseudo device autovivification
      $device->set_column(is_pseudo => \'true') if not $device->is_pseudo;
      debug sprintf 'snmp transport running in offline mode for: [%s]', $device->ip;
  }

  # any net-snmp options to add or override
  foreach my $k (keys %{ setting('net_snmp_options') }) {
    $snmp_args{ $k } = setting('net_snmp_options')->{ $k };
  }

  if (scalar keys %{ setting('net_snmp_options') }
      or not $snmp_args{BulkWalk}) {
    foreach my $k (sort keys %snmp_args) {
        next if $k eq 'MibDirs';
        debug sprintf 'snmp transport conf: %s => %s', $k, $snmp_args{ $k };
    }
  }

  # get the community string(s)
  my @communities = $snmp_args{Offline}
    ? ({read => 1, write => 0, only => $device->ip, community => 'public'})
    : get_communities($device, $mode);

  # which SNMP versions to try and in what order
  my $forced = ( $snmp_args{Offline} ? undef
    : acl_matches($device, 'snmpforce_v3') ? 3
    : acl_matches($device, 'snmpforce_v2') ? 2
    : acl_matches($device, 'snmpforce_v1') ? 1 : undef );
  my @versions = ($forced ? ($forced) : (reverse (1 .. (setting('snmpver') || 3))));

  # only entries that suit the forced version
  @communities = grep { $_ and (exists $_->{community} xor $forced == 3) } @communities
    if $forced;
  debug sprintf '[%s] no device_auth entry suits snmpforce_v%s', $device->ip, $forced
    if $forced and not scalar @communities;

  # use existing or new device class
  my @classes = ($useclass || 'SNMP::Info');
  if ($device->snmp_class and not $useclass) {
      unshift @classes, $device->snmp_class;
  }

  # try last known-good by tag if it's stored
  # this gets in the way of SNMP version upgrade (2 to 3)
  # but can use only/no or snmpforce_v* to get around that

  my $tag_name = 'snmp_auth_tag_'. $mode;
  my $stored_tag = eval { $device->community->$tag_name };

  if ($device->in_storage and $stored_tag and scalar @communities) {
      my $comm = $communities[0];
      # a tag that is not in device_auth now may be from an older configuration
      my $is_known = (($comm->{tag} // '') eq $stored_tag);
      debug sprintf '[%s:%s] try_connect with %s',
          $snmp_args{DestHost}, $snmp_args{RemotePort},
          ($is_known ? "cached tag $stored_tag" : 'last known credentials');

      my $ver = (exists $comm->{community} ? ($forced || 2) : 3);
      my %local_args = (%snmp_args,
        Version => $ver, Retries => 0, Timeout => $snmp_fast_connect_timeout);
        
      my $info = _try_connect($device, $classes[0], $comm, $mode, \%local_args,
            ($useclass ? 0 : 1) );
      # if successful, restore the default/user timeouts and return
      if ($info) {
          my $snmp = _reconnect_in_class($info, $classes[0], $useclass,
            %snmp_args, Version => $ver, _mk_info_commargs($comm));
          return $snmp if $snmp;
      }
  }

  # try the communities in a fast pass using best version

  VERSION: foreach my $ver ($forced ? ($forced) : (3, 2)) {
      my %local_args = (%snmp_args,
        Version => $ver, Retries => 0, Timeout => $snmp_fast_connect_timeout);

      COMMUNITY: foreach my $comm (@communities) {
          next unless $comm;

          next if $ver eq 3 and exists $comm->{community};
          next if $ver ne 3 and !exists $comm->{community};

          my $info = _try_connect($device, $classes[0], $comm, $mode, \%local_args,
            ($useclass ? 0 : 1) );

          # if successful, restore the default/user timeouts and return
          if ($info) {
              my $snmp = _reconnect_in_class($info, $classes[0], $useclass,
                %snmp_args, Version => $ver, _mk_info_commargs($comm));
              return $snmp if $snmp;
          }
      }
  }

  # then revert to conservative settings and repeat with all versions

  # unless user wants just the fast connections for bulk discovery
  # or we are on the first discovery attempt of a new device
  return if setting('snmp_try_slow_connect') == false;

  CLASS: foreach my $class (@classes) {
      next unless $class;

      VERSION: foreach my $ver (@versions) {
          next unless $ver;
          my %local_args = (%snmp_args, Version => $ver);

          COMMUNITY: foreach my $comm (@communities) {
              next unless $comm;

              next if $ver eq 3 and exists $comm->{community};
              next if $ver ne 3 and !exists $comm->{community};

              my $info = _try_connect($device, $class, $comm, $mode, \%local_args,
                ($useclass ? 0 : 1) );
              return $info if $info;
          }
      }
  }

  return undef;
}

# the session to use after a fast attempt found the credentials that work. an
# answer can be later than the fast timeout, and a class chosen without it is a
# generic one, so what is missing is asked again with the normal timeout
sub _reconnect_in_class {
  my ($info, $known_class, $useclass, %snmp_args) = @_;
  my $class = $known_class;

  if (not $useclass) {
      $class = ($info->offline or _has_class_facts($info))
        ? ($info->device_type // $known_class)
        : _class_at_normal_timeout($known_class, %snmp_args);
      return undef unless $class;
  }

  Module::Load::load $class;
  return $class->new(%snmp_args, ($info->offline ? (Cache => $info->cache) : ()));
}

# what SNMP::Info chooses a class from
sub _has_class_facts {
  my $info = shift;
  return not scalar grep { not defined $info->$_ } qw/layers description id/;
}

# undef when the device did not answer, as any class would be a guess
sub _class_at_normal_timeout {
  my ($class, %snmp_args) = @_;

  # a second look from the class found, as it can read these in its own way
  foreach my $look (1, 2) {
      Module::Load::load $class;
      my $info = $class->new(%snmp_args) or return undef;

      foreach my $fact (qw/layers description id/) {
          $info->error; # clears it
          next if defined $info->$fact or ($info->error // '') !~ m/timeout/i;
          debug sprintf '[%s] no answer for %s, so no device class is chosen',
            $snmp_args{DestHost}, $fact;
          return undef;
      }

      my $found = $info->device_type or return undef;
      return $found if $found eq $class;
      $class = $found;
  }

  return $class;
}

sub _try_connect {
  my ($device, $class, $comm, $mode, $snmp_args, $reclass) = @_;
  my %comm_args = _mk_info_commargs($comm);
  my $debug_comm = '<hidden>';
  if ($ENV{ND2_SHOW_COMMUNITY} || $ENV{SHOW_COMMUNITY}) {
    $debug_comm = ($comm->{community} ||
      (sprintf 'v3:%s:%s/%s', ($comm->{user},
                              ($comm->{auth}->{proto} || 'noAuth'),
                              ($comm->{priv}->{proto} || 'noPriv'))) );
  }
  my $info = undef;

  try {
      $snmp_args->{Offline} || debug
        sprintf '[%s:%s] try_connect with v: %s, t: %s, r: %s, class: %s%s, comm: %s',
          $snmp_args->{DestHost}, $snmp_args->{RemotePort},
          $snmp_args->{Version}, ($snmp_args->{Timeout} / 1000000), $snmp_args->{Retries},
          $class,
          ($comm->{tag} ? ', tag: '. $comm->{tag} : ''), $debug_comm;
      Module::Load::load $class;

      $info = $class->new(%$snmp_args, %comm_args) or return;
      $info = ($mode eq 'read' ? _try_read($info, $device, $comm)
                               : _try_write($info, $device, $comm));

      # first time a device is discovered, re-instantiate into specific class
      if ($reclass and $info and ($info->device_type // '') ne $class) {
          $class = $info->device_type // $class;
          $info->offline || debug
            sprintf '[%s:%s] try_connect with v: %s, new class: %s, comm: %s',
              $snmp_args->{DestHost}, $snmp_args->{RemotePort},
              $snmp_args->{Version}, $class, $debug_comm;

          Module::Load::load $class;
          $info = $class->new(%$snmp_args, %comm_args);

          if ($info->offline) {
              add_snmpinfo_aliases($info);
              fixup_browser_from_aliases($device, $info);
          }
      }
      else {
          add_snmpinfo_aliases($info) if $info and $info->offline;
      }
  }
  catch {
      my $ex = $_;
      # the job timeout (Sys::SigAction's empty hashref) must reach the
      # Runner as it is: turned into a string here, the job carried on with
      # no timeout left and tried every device_auth stanza again for an hour
      die $ex if ref $ex and refaddr($ex) == refaddr(Sys::SigAction::TIMEDOUT());

      my $err = !defined $ex ? '(undef)'
                       : !ref $ex ? do { (my $e = "$ex") =~ s/ at \S+ line \d+.*//s; $e }
                       : (blessed $ex && $ex->can('message')) ? $ex->message
                       : (ref $ex eq 'HASH') ? ($ex->{message} || $ex->{error} || join('; ', map { "$_: $ex->{$_}" } sort keys %$ex) || '(empty hashref - MCE worker killed or timed out)')
                       : "$ex";
      $err = ref($ex) || '(empty)' unless length $err;
      $err = strip_bind_values($err);
      debug sprintf 'caught error in try_connect: %s', $err;
      undef $info;
      die "exception in SNMP - could be job timeout or crash: $err\n";
      # use DDP; debug p $_;
  };

  return $info;
}

sub _try_read {
  my ($info, $device, $comm) = @_;

  return undef unless (
    (not defined $info->error)
    and (defined $info->uptime or defined $info->hrSystemUptime or defined $info->sysUpTime)
    and ($info->layers or $info->description)
    and $info->class
  );

  return $info if $info->offline;
  
  $device->in_storage
    ? $device->update({snmp_ver => $info->snmp_ver})
    : $device->set_column(snmp_ver => $info->snmp_ver);

  # also when v3 connects, which needs no stored community
  my $is_v3 = ($info->snmp_ver and $info->snmp_ver == 3);
  if ($comm->{community} or $is_v3) {
      my $new_comm = ($is_v3 ? undef : $comm->{community});
      $device->in_storage
        ? $device->update({snmp_comm => $new_comm})
        : $device->set_column(snmp_comm => $new_comm);
  }

  # regardless of device in storage, save the hint
  $device->update_or_create_related('community', {
    ($comm->{tag} ? (snmp_auth_tag_read => $comm->{tag}) : ()),
    ($is_v3 ? (snmp_comm_rw => undef) : ()),
  }) if $comm->{tag} or ($is_v3 and $device->in_storage);

  return $info;
}

sub _try_write {
  my ($info, $device, $comm) = @_;

  my $loc = $info->load_location;
  $info->set_location($loc) or return undef;
  return undef unless ($loc eq $info->load_location);

  $device->in_storage
    ? $device->update({snmp_ver => $info->snmp_ver})
    : $device->set_column(snmp_ver => $info->snmp_ver);

  # one of these two cols must be set
  $device->update_or_create_related('community', {
    ($comm->{tag} ? (snmp_auth_tag_write => $comm->{tag}) : ()),
    # (as in _try_read)
    (($info->snmp_ver and $info->snmp_ver == 3) ? (snmp_comm_rw => undef)
      : $comm->{community} ? (snmp_comm_rw => $comm->{community}) : ()),
  });

  return $info;
}

sub _mk_info_commargs {
  my $comm = shift;
  return () unless ref {} eq ref $comm and scalar keys %$comm;

  return (Community => $comm->{community})
    if exists $comm->{community};

  my $seclevel =
    (exists $comm->{auth} ?
    (exists $comm->{priv} ? 'authPriv' : 'authNoPriv' )
                          : 'noAuthNoPriv');

  return (
    SecName  => $comm->{user},
    SecLevel => $seclevel,
    ( exists $comm->{auth} ? (
      AuthProto => uc ($comm->{auth}->{proto} || 'MD5'),
      AuthPass  => ($comm->{auth}->{pass} || ''),
      ( exists $comm->{priv} ? (
        PrivProto => uc ($comm->{priv}->{proto} || 'DES'),
        PrivPass  => ($comm->{priv}->{pass} || ''),
      ) : ()),
    ) : ()),
  );
}

true;
