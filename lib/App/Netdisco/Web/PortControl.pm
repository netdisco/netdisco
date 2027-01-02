package App::Netdisco::Web::PortControl;

use Dancer ':syntax';
use Dancer::Plugin::Ajax;
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::JobQueue qw/jq_insert jq_userlog/;
use App::Netdisco::Util::Port qw/
  device_acl_by_role_check port_custom_field_check action_changes_acl
  custom_field_setting_check
/;
use App::Netdisco::Backend::Job;
use App::Netdisco::Util::Configuration qw/split_params_to_config/;
use App::Netdisco::Util::Web qw/job_client_address logged_client_address/;

my %action_map = (
  'location' => 'location',
  'contact'  => 'contact',
  'c_port'   => 'portcontrol',
  'c_name'   => 'portname',
  'c_pvid'   => 'vlan',
  'c_power'  => 'power',
);

sub _action_for_field {
    my $field = shift;
    return undef unless defined $field and length $field;
    return $action_map{ $field } if exists $action_map{ $field };
    return $field
      if scalar grep {$_ eq $field} @{ setting('_inline_actions') || [] };
    return undef;
}

# A port name, location or contact is text written to the device as typed,
# but a job's subaction is read for configuration overrides first, so a name
# such as "Studio=A" was taken as an override: refused for port_control users,
# and written as an empty name for admins. Text that would parse that way is
# sent as an explicit value, which carries no overrides. It is escaped to
# ASCII because split_params_to_config decodes JSON as UTF-8 bytes, and an
# unescaped "Café=1" would fail to parse and be read as key=value again.
sub _as_plain_value {
    my $text = shift;
    # left as they are, to be refused below
    return $text if not defined $text or ref $text or $text =~ m/\0/;

    my ($value, $overrides) = split_params_to_config($text);
    return $text if not $overrides and defined $value and $value eq $text;
    return to_json({ value => $text }, { ascii => 1 });
}

ajax '/ajax/portcontrol' => require_any_role [qw(admin port_control)] => sub {
    send_error('No device/port/field', 400)
      unless param('device') and (param('port') or param('field'));

    my $action = _action_for_field( param('field') );
    send_error('Unknown field. Send one of location, contact, c_port, c_name,'
      .' c_pvid, c_power, or a configured custom field.', 400)
      unless defined $action;

    # the details view offers these controls only for a device the role ACL
    # covers, and the custom fields reach the queue without a worker check
    # phase to scope them
    send_error('Forbidden', 403)
      unless user_has_role('admin')
          or device_acl_by_role_check( param('device'), logged_in_user );

    my $log = sprintf 'd:[%s] p:[%s] f:[%s]. a:[%s] v[%s]',
      param('device'), (param('port') // ''), param('field'),
      (param('action') || ''), (param('value') || '');

    my $subaction = ($action =~ m/^(?:power|portcontrol)/
      ? (param('action') ."-other")
      : param('value'));
    my $job_subaction = ($action =~ m/^(?:portname|location|contact)$/
      ? _as_plain_value($subaction) : $subaction);

    # plain text only, for an admin too. The exception is an admin's custom field
    # edit, which jq_insert writes itself.
    send_error('Configuration overrides, lists and null characters are not'
      .' accepted in a port or value. Send the port name and value on their'
      .' own, as plain text.', 403)
      if not (user_has_role('admin') and $action =~ m/^cf_/)
         and App::Netdisco::Backend::Job->carries_config_overrides({
           action => $action, port => param('port'), subaction => $job_subaction });

    my $refusal = App::Netdisco::Backend::Job->refused_overrides({
      action => $action, port => param('port'), subaction => $job_subaction });
    send_error($refusal, 403) if $refusal;

    send_error('The field is used in an access rule, so only an admin can change it', 403)
      if not user_has_role('admin') and action_changes_acl($action);

    # a port's custom field has no worker check either, so the port is checked
    # here (after the above, which refuses text that is not a port name)
    send_error('Port is outside your port control role', 403)
      unless user_has_role('admin') or $action !~ m/^cf_/ or not length(param('port') // '')
          or port_custom_field_check( param('device'), param('port'), logged_in_user );

    send_error('The field cannot be changed here. Netdisco fills it from the device'
      .' (snmp_object in custom_fields), or its no and only lists leave out this'
      .' device or port.', 403)
      unless user_has_role('admin') or $action !~ m/^cf_/
          or custom_field_setting_check( $action, param('device'), param('port') );

    schema(vars->{'tenant'})->txn_do(sub {
      if (length(param('port') // '')) { # a port can be named 0
          my $act = "$action $subaction";
          $act =~ s/-other$//;
          $act =~ s/^portcontrol/port/;
          $act =~ s/^device_port_custom_field_/custom_field: /;

          schema(vars->{'tenant'})->resultset('DevicePortLog')->create({
            ip => param('device'),
            port => param('port'),
            action => $act,
            username => session('logged_in_user'),
            userip => logged_client_address(),
            reason => (param('reason') || 'other'),
            log => param('log'),
          });
      }

      jq_insert({
        device => param('device'),
        port => param('port'),
        action => $action,
        subaction => $job_subaction,
        username => session('logged_in_user'),
        userip => job_client_address(),
        log => $log,
      });
    });

    content_type('application/json');
    to_json({});
};

ajax '/ajax/userlog' => require_login sub {
    my @jobs = jq_userlog( session('logged_in_user') );

    my %status = (
      'done' => [
        map  {s/\[\]/&lt;empty&gt;/; $_}
        map  { $_->log }
        grep { $_->status eq 'done' }
        grep { defined }
        @jobs
      ],
      'error' => [
        map  {s/\[\]/&lt;empty&gt;/; $_}
        map  { $_->log }
        grep { $_->status eq 'error' }
        grep { defined }
        @jobs
      ],
    );

    content_type('application/json');
    to_json(\%status);
};

true;
