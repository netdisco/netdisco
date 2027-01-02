package App::Netdisco::Util::DeviceAuth;

use Dancer qw/:syntax :script/;
use App::Netdisco::Util::DNS 'hostname_from_ip';
use App::Netdisco::Util::Permission 'check_acl';

use NetAddr::IP::Lite ':lower';
use Storable 'dclone';
use Try::Tiny;

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/
  fixup_device_auth get_external_credentials
  device_auth_warnings open_credentials_warning
  acl_rules group_rules
/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::DeviceAuth

=head1 DESCRIPTION

Helper functions for device authentication.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=head2 fixup_device_auth

Rebuilds the C<device_auth> config with missing defaults and other fixups for
config changes over time. Returns a list which can replace C<device_auth>.

=cut

sub fixup_device_auth {
  my $da = dclone (setting('device_auth') || []);
  my $sa = dclone (setting('snmp_auth')   || []);

  die "error: both snmp_auth and device_auth are defined!\n"
    . "move snmp_auth config into device_auth and remove snmp_auth.\n"
    if scalar @$da and scalar @$sa;

  my $config = ((scalar @$da) ? $da : $sa);
  my @new_stanzas = ();
  my $lone_communities = 0;

  # new style snmp config
  foreach my $stanza (@$config) {
    # user tagged
    my $tag = '';
    if (1 == scalar keys %$stanza) {
      $tag = (keys %$stanza)[0];
      $stanza = $stanza->{$tag};

      # corner case: untagged lone community
      # (numbered, because tags are shown and logged)
      if ($tag eq 'community') {
          $tag = 'community_'. ++$lone_communities;
          $stanza = {community => $stanza};
      }
    }

    # defaults
    $stanza->{tag} ||= $tag;
    $stanza->{read} = 1 if !exists $stanza->{read};
    # YAML reads no and off as text, which would count as true
    foreach my $mode (qw/read write/) {
      next unless defined $stanza->{$mode} and not ref $stanza->{$mode}
        and $stanza->{$mode} =~ m/^(?:no|off|false)$/i;
      warning sprintf 'config: device_auth "%s" has %s set to a word that YAML'
        .' reads as text; it is taken as false. Write true or false, without'
        .' quotes.', $stanza->{tag}, $mode;
      $stanza->{$mode} = 0;
    }
    $stanza->{no}   ||= [];
    $stanza->{only} ||= ['group:__ANY__'];

    die "error: config: snmpv2 community in device_auth must be single item, not list\n"
      if ref $stanza->{community};

    die "error: config: stanza in device_auth must have a tag\n"
      if not $stanza->{tag} and exists $stanza->{user};

    push @new_stanzas, $stanza;
  }

  # import legacy sshcollector configuration
  my @sshcollector = @{ dclone (setting('sshcollector') || []) };
  foreach my $stanza (@sshcollector) {
    # defaults
    $stanza->{driver} = 'cli';
    $stanza->{read} = 1;
    $stanza->{no}   ||= [];

    # fixups
    $stanza->{only} ||= [ scalar delete $stanza->{ip} ||
                          scalar delete $stanza->{hostname} ];
    $stanza->{username} = scalar delete $stanza->{user};

    push @new_stanzas, $stanza;
  }

  # legacy config
  # note: read strings tried before write
  # note: read-write is no longer used for read operations

  push @new_stanzas, map {{
    read => 1, write => 0,
    no => [], only => ['group:__ANY__'],
    community => $_,
  }} @{setting('community') || []};

  push @new_stanzas, map {{
    write => 1, read => 0,
    no => [], only => ['group:__ANY__'],
    community => $_,
  }} @{setting('community_rw') || []};

  foreach my $stanza (@new_stanzas) {
    $stanza->{driver} ||= 'snmp'
      if exists $stanza->{community}
         or exists $stanza->{user};
  }

  return @new_stanzas;
}

=head2 device_auth_warnings

Returns a message for each C<device_auth> entry which is limited only by
properties that a device reports, such as C<vendor:cisco>, and for each SNMPv3
entry with C<priv> but no C<auth>, which is used without encryption.

Groups made in the ACL Manager are not followed, because the database must not be
read before the backend forks.

=cut

# columns of the device table which discover fills from what the device says.
# (dns is not one, as it comes from the DNS server)
my %REPORTED = map {($_ => 1)} qw/
  chassis_id contact description fan layers location mac model name num_ports
  os os_ver pae_is_enabled ps1_status ps1_type ps2_status ps2_type serial slots
  snmp_class snmp_engineid snmp_ver uptime vendor vtp_domain vtp_mode
/;

sub device_auth_warnings {
  my @messages = ();
  my $position = 0;

  foreach my $stanza (@{ setting('device_auth') || [] }) {
    ++$position;
    my $entry = ($stanza->{tag} ? qq{entry with tag "$stanza->{tag}"} : "entry number $position");

    push @messages, "device_auth $entry has priv but no auth, so SNMPv3 is used"
      .' with neither encryption nor authentication. Add auth, with its pass and proto.'
      if exists $stanza->{user} and exists $stanza->{priv} and not exists $stanza->{auth};

    my %reported = map {($_ => 1)} _reported_properties($stanza->{no}),
      (_needs_address($stanza->{only}) ? () : _reported_properties($stanza->{only}));
    next unless scalar keys %reported;

    push @messages, sprintf 'device_auth %s is limited by what a device reports about itself (%s),'
      .' which does not identify it. Limit the entry by address as well.',
      $entry, join(', ', sort keys %reported);
  }

  return @messages;
}

# the rules in an ACL, which can also be one rule, or the name of a setting
sub acl_rules {
  my $acl = shift;
  $acl = setting($acl) if defined $acl and not ref $acl and exists config->{$acl};
  return grep { defined } (ref [] eq ref $acl ? @$acl : $acl);
}

sub group_rules { return acl_rules((setting('host_groups') || {})->{ (shift) }) }

sub _reported_properties {
  my ($acl, $seen) = @_;
  $seen ||= {};
  my @found = ();

  foreach my $rule (grep { not ref } acl_rules($acl)) {
    if ($rule =~ m/^!?group:(.+)$/) {
      push @found, _reported_properties([group_rules($1)], $seen) unless $seen->{$1}++;
    }
    elsif ($rule =~ m/^!?([^:]+):/ and $REPORTED{$1}) {
      push @found, $1;
    }
  }
  return @found;
}

# true if nothing matches the ACL without being at an address that it names
sub _needs_address {
  my ($acl, $inside) = @_;
  my @rules = acl_rules($acl);
  my $all = scalar grep { $_ eq 'op:and' } @rules;
  @rules  = grep { $_ ne 'op:and' } @rules;

  my $bound = scalar grep { _rule_needs_address($_, $inside || {}) } @rules;
  return ($all ? $bound : ($bound and $bound == @rules));
}

sub _rule_needs_address {
  my ($rule, $inside) = @_;
  return false if ref $rule or $rule =~ m/^!/;

  if ($rule =~ m/^group:(.+)$/) {
    return false if $inside->{$1};
    return _needs_address([group_rules($1)], { %$inside, $1 => 1 });
  }

  # a range, such as 192.0.2.1-9 or 2001:db8::1-f
  return true if $rule =~ m/^[a-f0-9:.]+[:.][a-f0-9]+-[a-f0-9]+$/i;
  return false unless $rule =~ m{^[a-f0-9:.]+(?:/[0-9.]+)?$}i;
  my $prefix = NetAddr::IP::Lite->new($rule);
  return ($prefix and $prefix->masklen > 0);
}

=head2 open_credentials_warning

Returns a message when C<device_auth>, C<discover_only> and C<discover_no> set no
limit on the addresses that discovery uses SNMP credentials for. Returns undef
otherwise, or when neighbors are not queued.

=cut

sub open_credentials_warning {
  return undef unless setting('discover_neighbors') and setting('queue_neighbors');

  my @open = ();
  my $position = 0;
  foreach my $stanza (@{ setting('device_auth') || [] }) {
    ++$position;
    next unless ($stanza->{driver} || '') eq 'snmp' and $stanza->{read}
      and _has_no_limit($stanza);
    push @open, ($stanza->{tag} || "number $position");
  }
  return undef unless scalar @open;

  return sprintf 'SNMP credentials are used for any address that a neighbor or routing peer'
    .' reports (device_auth: %s). To limit this, list your device networks in'
    .' discover_only, or in "only" for each device_auth entry.', join(', ', @open);
}

# Addresses that no list of device networks has, unless it has them all. They
# are only compared with the rules, and never contacted.
my @OUTSIDE = (['1.2.3.4', '240.0.0.1'], ['2620::1', '2001:2::1']);

# true if the "only" lists have all the IPv4, or all the IPv6, addresses below, and the
# "no" lists leave one of them. A "no" list may well hold the reserved ranges.
sub _has_no_limit {
  my $stanza = shift;
  my @no   = map { [acl_rules($_)] } setting('discover_no'), $stanza->{no};
  my @only = grep { scalar @$_ } map { [acl_rules($_)] } setting('discover_only'), $stanza->{only};

  foreach my $family (@OUTSIDE) {
    next if scalar grep { _is_left_out($_, \@only) } @$family;
    return true if scalar grep { not _is_listed($_, \@no) } @$family;
  }
  return false;
}

sub _is_listed {
  my ($address, $lists) = @_;
  return scalar grep { _matches_address($address, $_) } @$lists;
}

sub _is_left_out {
  my ($address, $lists) = @_;
  return scalar grep { not _matches_address($address, $_) } @$lists;
}

# As check_acl, but looks up no names, which could hold up the start of the
# backend. A device that is not known yet matches no name, tag or property.
sub _matches_address {
  my ($address, $rules, $inside) = @_;
  $inside ||= {};
  my $all = scalar grep { $_ eq 'op:and' } @$rules;

  foreach my $rule (grep { $_ ne 'op:and' } @$rules) {
    my $holds = (not ref $rule and $rule =~ m/^!/); # no match, unless negated

    if ($rule =~ m/^!?group:(.+)$/) {
      $holds = ($holds xor (not $inside->{$1}
        and _matches_address($address, [group_rules($1)], { %$inside, $1 => 1 })));
    }
    # an IPv4 rule leaves out IPv6 addresses, negated or not, so all of it goes
    elsif ($rule =~ m{^!?(?:any$|default$|0/0$|[0-9]+\.[0-9.]+|[a-f0-9.]*:[a-f0-9:.]*)(?:-[a-f0-9]+|/[0-9.]+)?$}i) {
      $holds = check_acl($address, [($all ? 'op:and' : ()), $rule]);
    }

    return true  if $holds and not $all;
    return false if $all and not $holds;
  }
  return $all ? true : false;
}

=head2 get_external_credentials( $device, $mode )

Runs a command to gather SNMP credentials or a C<device_auth> stanza.

Mode can be C<read> or C<write> and defaults to 'read'.

=cut

sub get_external_credentials {
  my ($device, $mode) = @_;
  my $cmd = (setting('get_credentials') || setting('get_community'));
  my $ip = $device->ip;
  my $host = ($device->dns || hostname_from_ip($ip) || $ip);
  $mode ||= 'read';

  # the command below reaches a shell, and this name comes from DNS, so fall
  # back to the address unless it is shaped like a hostname
  $host = $ip unless $host =~ m/^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$/;

  if (defined $cmd and length $cmd) {
      # replace variables
      $cmd =~ s/\%MODE\%/$mode/egi;
      $cmd =~ s/\%HOST\%/$host/egi;
      $cmd =~ s/\%IP\%/$ip/egi;

      my $result = (-r $cmd && ! -x $cmd) ? do { local (@ARGV, $/) = $cmd; <> } : `$cmd`;    # BACKTICKS
      return () unless defined $result and length $result;

      my @lines = split (m/\n/, $result);
      foreach my $line (@lines) {
          if ($line =~ m/^community\s*=\s*(.*)\s*$/i) {
              if (length $1 and $mode eq 'read') {
                  debug sprintf '[%s] external read credentials added',
                    $device->ip;

                  return map {{
                    read => 1,
                    only => [$device->ip],
                    community => $_,
                  }} split(m/\s*,\s*/,$1);
              }
          }
          elsif ($line =~ m/^setCommunity\s*=\s*(.*)\s*$/i) {
              if (length $1 and $mode eq 'write') {
                  debug sprintf '[%s] external write credentials added',
                    $device->ip;

                  return map {{
                    write => 1,
                    only => [$device->ip],
                    community => $_,
                  }} split(m/\s*,\s*/,$1);
              }
          }
          else {
            my $stanza = undef;
            try {
              $stanza = from_json( $line );
              debug sprintf '[%s] external credentials stanza added',
                $device->ip;
            }
            catch {
              info sprintf '[%s] error! failed to parse external credentials stanza',
                $device->ip;
            };
            return $stanza if ref $stanza;
          }
      }
  }

  return ();
}

true;
