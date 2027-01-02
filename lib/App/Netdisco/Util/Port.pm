package App::Netdisco::Util::Port;

use Dancer qw/:syntax :script/;
use Dancer::Plugin::DBIC 'schema';
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Util::Device 'get_device';
use App::Netdisco::Util::Permission qw/acl_matches acl_matches_only permitted_by_acl/;

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/
  port_acl_service port_acl_pvid port_acl_name
  port_acl_check port_acl_by_role_check device_acl_by_role_check
  port_custom_field_check action_changes_acl device_change_check
  custom_field_setting_check
  get_port get_iid get_powerid
  is_vlan_subinterface port_has_phone port_has_wap
  to_speed
/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::Port

=head1 DESCRIPTION

A set of helper subroutines to support parts of the Netdisco application.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=cut

# the role names a user holds. a role is a name in portctl_by_role, and an
# empty list means port_control is not scoped to any role
sub _user_portctl_roles {
  my $user = shift;
  my $roles = $user->portctl_roles;
  return () unless $roles and ref $roles eq ref [];
  return grep { defined and length } @$roles;
}

# one role ACL against a device and port. a device ACL permits every port on a
# matching device, and a hash of device => port pairs needs both to match
sub _role_allows_port {
  my ($acl, $device, $port) = @_;

  if (ref $acl eq q{} or ref $acl eq ref []) {
      return acl_matches($device, $acl) ? true : false;
  }
  elsif (ref $acl eq ref {}) {
      foreach my $key (keys %$acl) {
          # lhs matches device, rhs matches port
          next unless $key and $acl->{$key};
          return true if (acl_matches($device, $key)
                          and acl_matches_only($port, $acl->{$key}));
      }
  }
  return false;
}

# for changes with no port to match so the device must be matched
sub _role_allows_device {
  my ($acl, $device) = @_;

  if (ref $acl eq q{} or ref $acl eq ref []) {
      return acl_matches($device, $acl) ? true : false;
  }
  elsif (ref $acl eq ref {}) {
      foreach my $key (grep { defined } keys %$acl) {
          return true if acl_matches($device, $key);
      }
  }
  return false;
}

=head2 port_acl_by_role_check( $port, $device?, $user? )

=over 4

=item *

Permission check on C<portctl_by_role> if the device and user are provided. A
bare username will be promoted to a user instance.

A user may hold several roles and is permitted what any one of them permits.
A role which is not defined grants nothing, and a user whose roles are all
undefined is refused.

=back

Will return false if these checks fail, otherwise true.

=cut

sub port_acl_by_role_check {
  my ($port, $device, $user) = @_;

  # skip user acls for netdisco-do --force jobs
  # this avoids the need to create a netdisco user in the DB and give rights
  return true if $ENV{ND2_DO_FORCE};

  # portctl_by_role check
  if ($device and ref $device and $user) {
    $user = ref $user ? $user :
      schema('netdisco')->resultset('User')
                        ->find({ username => $user });
    return false unless $user;

    # special case admin user allowed to continue, because
    # they can submit port control jobs
    return true if ($user->admin and $user->port_control);

    my @roles = _user_portctl_roles($user);

    # a user holds the union of their roles' rights, and a role missing
    # from portctl_by_role grants nothing
    foreach my $role (@roles) {
        my $acl = setting('portctl_by_role')->{$role} or next;
        return true if _role_allows_port($acl, $device, $port);
    }

    # roles were assigned but none of them allowed this, so the user must not fall back to any-port
    return false if scalar @roles;

    # if the user has "Enabled (any port)" setting
    return $user->port_control;
  }

  return false;
}

=head2 port_acl_check( $port, $device?, $user? )

=over 4

=item *

Permission check that C<portctl_no> and C<portctl_only> pass for the device.

=back

Will return false if these checks fail, otherwise true.

=cut

sub port_acl_check {
  my ($port, $device, $user) = @_;
  # the device and not its address, which has no tags, fields or properties
  $device = get_device($port->ip) if not ref $device;

  # check for limits on devices
  return false if acl_matches($device, 'portctl_no');
  return false unless acl_matches_only($device, 'portctl_only');

  return true;
}

=head2 port_acl_service( $port, $device?, $user? )

Checks if admin up/down or PoE status on a port can be changed.

Returns false if the request should be denied, true if OK to proceed.

First checks C<portctl_nameonly>, C<portctl_uplinks>, C<portctl_nowaps>, and
C<portctl_nophones>.

Then checks according to C<port_acl_check> and C<port_acl_by_role_check> above.

=cut

sub port_acl_service {
  my ($port, $device, $user) = @_;

  return false if setting('portctl_nameonly');

  return false if setting('portctl_nowaps') and port_has_wap($port);
  return false if setting('portctl_nophones') and port_has_phone($port);

  return false if (not setting('portctl_uplinks')) and
    (($port->is_uplink or $port->remote_type
      or $port->is_master or is_vlan_subinterface($port)) and not
     (port_has_wap($port) or port_has_phone($port)));

  return false if not port_acl_check(@_);
  return port_acl_by_role_check(@_);
}

=head2 port_acl_pvid( $port, $device?, $user? )

Checks if native vlan (pvid) on a port can be changed.

Returns false if the request should be denied, true if OK to proceed.

First checks C<portctl_native_vlan>;

Then checks according to C<port_acl_service>.

=cut

sub port_acl_pvid {
  my ($port, $device, $user) = @_;

  return false unless setting('portctl_native_vlan');
  return port_acl_service(@_);
}

=head2 device_acl_by_role_check( $device, $user? )

Permission check on C<portctl_by_role> for a change which belongs to the
device rather than to one of its ports, such as its location or contact.

A role ACL naming devices and ports is matched on the device alone, because
there is no port to match. This is the same decision the device details view
makes when it chooses whether to render an editable cell.

As for ports, a user holding several roles is permitted what any one permits.

Returns false if the request should be denied, true if OK to proceed.

=cut

sub device_acl_by_role_check {
  my ($device, $user) = @_;

  # skip user acls for netdisco-do --force jobs, as port_acl_by_role_check does
  return true if $ENV{ND2_DO_FORCE};
  return false unless $device and $user;

  $user = ref $user ? $user :
    schema('netdisco')->resultset('User')
                      ->find({ username => $user });
  return false unless $user;
  return false unless $user->port_control;
  return true if $user->admin;
  my @roles = _user_portctl_roles($user);
  return true unless scalar @roles;

  # a role may name properties of the device, which its address does not have
  if (not ref $device) {
      $device = get_device($device);
      return false unless $device and $device->in_storage;
  }

  foreach my $role (@roles) {
      my $acl = setting('portctl_by_role')->{$role} or next;
      return true if _role_allows_device($acl, $device);
  }

  # assigned an unknown role or a role that does not work for this device
  return false;
}

=head2 action_changes_acl( $action )

True if the job action writes a custom field, location or contact which an
access rule reads, such as C<cf:name:value>. Every setting is searched.

=cut

sub action_changes_acl {
  my $action = shift;
  my $property = ($action =~ m/^cf_(.+)/s        ? "cf:$1"
                : $action =~ m/^(location|contact)$/ ? $1 : undef);
  return false if not defined $property;

  # a job's device_auth holds only the entries that suit its device
  my @rules = (values %{ config() },
    @{ $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH || [] });
  my $column = ($action =~ m/^cf_/ ? 'custom_fields' : undef);

  while (scalar @rules) {
      my $rule = shift @rules;
      if (ref [] eq ref $rule)    { push @rules, @$rule }
      elsif (ref {} eq ref $rule) { push @rules, %$rule }
      elsif (defined $rule and not ref $rule) {
          return true if $rule =~ m/^!?\Q$property\E:/;
          return true if $column and $rule =~ m/^!?\Q$column\E:/;
      }
  }
  return false;
}

=head2 device_change_check( $device, $action, $user? )

Checks if the action, such as C<location> or C<contact>, may change the device.

An admin is permitted. Any other user is refused when C<action_changes_acl> is
true for the action, and otherwise checked with C<device_acl_by_role_check>.

Returns false if the request should be denied, true if OK to proceed.

=cut

sub device_change_check {
  my ($device, $action, $user) = @_;

  # skip user acls for netdisco-do --force jobs, as port_acl_by_role_check does
  return true if $ENV{ND2_DO_FORCE};
  return false unless $user;

  $user = ref $user ? $user :
    schema('netdisco')->resultset('User')
                      ->find({ username => $user });
  return false unless $user;
  return true if $user->admin;

  return false if action_changes_acl($action);
  return device_acl_by_role_check($device, $user);
}

=head2 port_custom_field_check( $device, $portname, $user )

Checks if a custom field of a port can be changed, which the web and API routes
write themselves without a worker to check the port.

Returns false if the port is not known, or if C<port_acl_by_role_check> does.

=cut

sub port_custom_field_check {
  my ($device, $portname, $user) = @_;
  ($device, my $port) = get_port($device, $portname);
  return false unless $device and $port;
  return port_acl_by_role_check($port, $device, $user);
}

=head2 custom_field_setting_check( $action, $device, $portname? )

Checks a custom field's own entry in C<custom_fields> before a web or API
route writes it, as the pages do before they offer it.

Returns false if Netdisco fills the field itself (C<snmp_object>), or if its
C<no> and C<only> lists leave out the device (for a port's field, the port).
C<editable> is not checked: it says what the pages offer, and the API writes a
field without it.

=cut

sub custom_field_setting_check {
  my ($action, $device, $portname) = @_;
  my $is_port = length($portname // ''); # a port can be named 0
  my ($config) = grep {$_->{name} and ('cf_'. $_->{name}) eq $action}
    @{ setting('custom_fields')->{$is_port ? 'device_port' : 'device'} || [] };
  return true unless $config;

  return false if $config->{snmp_object};
  return true unless $config->{no} or $config->{only};

  my $thing = ($is_port ? scalar get_port($device, $portname)
                         : get_device($device));
  return (($thing and permitted_by_acl($thing, $config)) ? true : false);
}

=head2 port_acl_name( $port, $device?, $user? )

Checks if name (description) on a port can be changed.

Returns false if the request should be denied, true if OK to proceed.

Only setting C<portctl_by_role> is checked.

=cut

sub port_acl_name { goto &port_acl_by_role_check }

# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

=head2 get_port( $device, $portname )

Given a device IP address and a port name, returns a L<DBIx::Class::Row>
object for the Port on the Device in the Netdisco database.

The device IP can also be passed as a Device C<DBIx::Class> object.

Returns C<undef> if the device or port are not known to Netdisco.

Returns C<($device_instance, $port_instance)> in list context, otherwise just
C<$port_instance>.

=cut

sub get_port {
  my ($device, $portname) = @_;

  # accept either ip or dbic object
  $device = get_device($device);

  return unless $device and $device->in_storage;

  my $port = schema(vars->{'tenant'})->resultset('DevicePort')->with_properties
    ->find({ip => $device->ip, port => $portname});

  return unless $port and $port->in_storage;

  return ( wantarray ? ($device, $port) : $port );
}

=head2 get_iid( $info, $port )

Given an L<SNMP::Info> instance for a device, and the name of a port, returns
the current interface table index for that port. This can be used in further
SNMP requests on attributes of the port.

Returns C<undef> if there is no such port name on the device.

=cut

sub get_iid {
  my ($info, $port) = @_;

  # accept either port name or dbic object
  $port = $port->port if ref $port;

  my $interfaces = $info->interfaces;
  my %rev_if     = reverse %$interfaces;
  my $iid        = $rev_if{$port};

  return $iid;
}

=head2 get_powerid( $info, $port )

Given an L<SNMP::Info> instance for a device, and the name of a port, returns
the current PoE table index for the port. This can be used in further SNMP
requests on PoE attributes of the port.

Returns C<undef> if there is no such port name on the device.

=cut

sub get_powerid {
  my ($info, $port) = @_;

  # accept either port name or dbic object
  $port = $port->port if ref $port;

  my $iid = get_iid($info, $port)
    or return undef;

  my $p_interfaces = $info->peth_port_ifindex;
  my %rev_p_if     = reverse %$p_interfaces;
  my $powerid      = $rev_p_if{$iid};

  return $powerid;
}

=head2 is_vlan_subinterface( $port )

Returns true if the C<$port> L<DBIx::Class> object represents a vlan
subinterface or is the logical parent of such a port.

This uses simple checks on the port I<type> and I<descr>, and therefore might
sometimes returns a false-negative result.

=cut

sub is_vlan_subinterface {
  my $port = shift;
  return true if $port->has_subinterfaces;

  my $is_vlan  = (($port->type and
    $port->type =~ /^(53|propVirtual|l2vlan|l3ipvlan|135|136|137)$/i)
    or ($port->port and $port->port =~ /vlan/i)
    or ($port->descr and $port->descr =~ /vlan/i)) ? 1 : 0;

  return $is_vlan;
}

=head2 port_has_phone( $port )

Returns true if the C<$port> L<DBIx::Class> object has a phone connected.

=cut

sub port_has_phone {
  my $row = shift;
  return $row->remote_is_phone if $row->can('remote_is_phone');
  my $properties = $row->properties;
  return ($properties ? $properties->remote_is_phone : undef);
}

=head2 port_has_wap( $port )

Returns true if the C<$port> L<DBIx::Class> object has a wireless AP  connected.

=cut

sub port_has_wap {
  my $row = shift;
  return $row->remote_is_wap if $row->can('remote_is_wap');
  my $properties = $row->properties;
  return ($properties ? $properties->remote_is_wap : undef);
}

# copied from SNMP::Info to avoid introducing dependency to web frontend
sub munge_highspeed {
    my $speed = shift;
    my $fmt   = "%d Mbps";

    if ( $speed > 9999999 ) {
        $fmt = "%d Tbps";
        $speed /= 1000000;
    }
    elsif ( $speed > 999999 ) {
        $fmt = "%.1f Tbps";
        $speed /= 1000000.0;
    }
    elsif ( $speed > 9999 ) {
        $fmt = "%d Gbps";
        $speed /= 1000;
    }
    elsif ( $speed > 999 ) {
        $fmt = "%.1f Gbps";
        $speed /= 1000.0;
    }
    return sprintf( $fmt, $speed );
}

=head2 to_speed( $speed )

Incorporate SNMP::Info C<munge_highspeed> to avoid extra dependency on web frontend.

=cut

sub to_speed {
  my $speed = shift or return '';
  return $speed if $speed =~ m/\D/;
  ($speed = munge_highspeed($speed / 1_000_000)) =~ s/\.0 ?//g;
  return $speed;
}

1;
