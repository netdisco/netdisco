package App::Netdisco::Util::StartupWarnings;

use Dancer qw/:syntax :script/;
use App::Netdisco::Util::DeviceAuth qw/acl_rules group_rules/;

use base 'Exporter';
our @EXPORT_OK = qw/uplink_protection_warning name_pattern_warning/;

=head1 NAME

App::Netdisco::Util::StartupWarnings

=head1 DESCRIPTION

Checks for combinations of settings that may not do what was intended. The
backend logs the messages when it starts. Rules made in the ACL Manager are not
checked.

=head1 uplink_protection_warning( )

Returns a message when C<portctl_uplinks> is off but uplinks are not known,
because neighbor discovery is off or skips some devices. Otherwise returns undef.

=cut

sub uplink_protection_warning {
  return undef if setting('portctl_uplinks') or setting('portctl_nameonly');

  return 'discover_neighbors is off, so Netdisco does not know most uplinks, and users with'
    .' port control can change them. Protect them with portctl_no or portctl_by_role, or'
    .' set portctl_uplinks to true if this is intended.'
    if not setting('discover_neighbors');

  return undef if _all_excluded([acl_rules(setting('skip_neighbors'))], [acl_rules(setting('portctl_no'))]);

  return 'Netdisco does not know most uplinks of the devices in skip_neighbors, so users with'
    .' port control can change them. List these devices in portctl_no too, or set'
    .' portctl_uplinks to true if this is intended.';
}

# true if portctl_no surely has each device that skip_neighbors has
sub _all_excluded {
  my ($skipped, $excluded) = @_;
  my @skipped = grep { length } @$skipped;
  return true if join("\0", sort @skipped) eq join("\0", sort @$excluded);

  # with op:and a device in portctl_no needs to match the other rules as well
  my %excluded = map {($_ => 1)} @$excluded;
  %excluded = () if $excluded{'op:and'};

  my @rules = grep { $_ ne 'op:and' } @skipped;
  my $found = scalar grep { $excluded{$_} } @rules;
  return ($found == @rules or ($found and @rules < @skipped));
}

=head1 name_pattern_warning( )

Returns a message when a rule uses the DNS name of a device, but C<no> in the
C<dns> setting keeps some names from being looked up. Otherwise returns undef.

=cut

# no devices are managed at these, so it does not matter that dns.no has them
my %NOT_MANAGED = map {($_ => 1)} qw{
  group:__LOCAL_ADDRESSES__ group:__LOOPBACK_ADDRESSES__
  fe80::/10 fe80::/64 169.254.0.0/16 ::1 127.0.0.0/8
};

sub name_pattern_warning {
  return undef
    if not scalar grep { length and not $NOT_MANAGED{$_} } acl_rules((setting('dns') || {})->{'no'});

  my %found = ();
  foreach my $name (map {("${_}_no", "${_}_only")} qw/arpnip discover macsuck nbtstat portctl/) {
    $found{$name} = 1 if _name_must_match(setting($name), ($name =~ m/_no$/));
  }
  foreach my $stanza (@{ setting('device_auth') || [] }) {
    $found{'device_auth'} = 1
      if _name_must_match($stanza->{no}, 1) or _name_must_match($stanza->{only}, 0);
  }
  my $roles = setting('portctl_by_role');
  foreach my $acl (ref {} eq ref $roles ? values %$roles : ()) {
    # the keys name devices, and the values their ports
    $found{'portctl_by_role'} = 1 if _name_must_match((ref {} eq ref $acl ? [keys %$acl] : $acl), 0);
  }
  return undef unless scalar keys %found;

  return sprintf 'The dns setting has addresses in "no" that are not looked up, so rules on a DNS'
    .' name do not match them, and do not exclude those devices (%s). List such devices by address.',
    join(', ', sort keys %found);
}

# true if the ACL has a name rule that lets a device in when it does not match.
# that is one in a "no" list, or a negated one in an "only" list
sub _name_must_match {
  my ($acl, $excludes, $inside) = @_;
  $inside ||= {};

  foreach my $rule (acl_rules($acl)) {
    if (ref $rule) {
      return true if ref qr// eq ref $rule and $excludes;
      next;
    }
    my ($negated, $plain) = ($rule =~ m/^(!?)(.*)$/s);
    my $lets_in = ($negated ? not $excludes : $excludes);

    return true if $plain =~ m/^dns:./ and $lets_in;
    return true if $plain =~ m/^group:(.+)$/ and not $inside->{$1}
      and _name_must_match([group_rules($1)], $lets_in, { %$inside, $1 => 1 });
  }
  return false;
}

true;
