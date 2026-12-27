#!/usr/bin/env perl

use strict;
use warnings;
no warnings qw/once redefine/; # for the glob overrides below

# A job from the web frontend or the API may override any setting except those
# that override_is_refused lists. Those choose what the backend runs, loads or
# logs in with, which belongs to whoever administers the backend host.
#
# The routes refuse such a job, and so does the backend when the job row holds
# a client address, which every route must therefore record. A job that
# netdisco-do queues has a username but no address, and may still override any
# setting.
#
# Only the DB edges are faked: the user, its roles, the device role check, the
# log rows and the queue insert. The routes, the role checks and the parser are
# the real ones. While a job is refused, nothing here may connect, run a
# command, or open a file outside the checkout.

my @reached;
our $watching = 0;

BEGIN {
  require Cwd;
  require Symbol;
  my $checkout = Cwd::getcwd();

  *CORE::GLOBAL::readpipe = sub { push @reached, "command: @_"; return };
  *CORE::GLOBAL::system   = sub { push @reached, "command: @_"; return -1 };
  *CORE::GLOBAL::connect  = sub (*$) { push @reached, 'socket'; return 0 };
  *CORE::GLOBAL::open     = sub (*;$@) {
    my $path = $_[-1];
    if ($watching and defined $path and not ref $path
        and ($path =~ m{\.\./|^\s*file:}
             or ($path =~ m{^[<>+\s]*/} and $path !~ m/\Q$checkout\E/))) {
      push @reached, "open: $path";
      return 0;
    }
    return CORE::open($_[0], $_[1], @_[2 .. $#_]) if not defined $_[0];
    my $handle = Symbol::qualify_to_ref($_[0], scalar caller);
    return @_ == 1 ? CORE::open($handle)
         : @_ == 2 ? CORE::open($handle, $_[1])
                   : CORE::open($handle, $_[1], @_[2 .. $#_]);
  };

  # Plack::Middleware::Static needs the directory to build the PSGI app
  $ENV{DANCER_PUBLIC} ||= "$checkout/share/public";

  require DBI;
  *DBI::connect = sub { push @reached, 'database'; die "no database in this test\n" };
}

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Backend::Job;
use App::Netdisco::Util::JobAction 'override_is_refused';
use App::Netdisco::Util::ManagedConfig ();
use MIME::Base64 'encode_base64';
use HTTP::Request ();
use HTTP::Message::PSGI ();
use JSON::PP ();
use Plack::Util ();
use Dancer ':tests';
use Dancer::Test;
no warnings 'redefine'; # Dancer turns every warning back on

config->{logger} = 'null';

my $json = JSON::PP->new->canonical;

# only ever stored as a setting, never run
my $COMMAND = 'placeholder-command';

# Dancer calls each JSON engine option as a method, so this records a call
# that the stubs above cannot see
sub engine_option { push @reached, 'engine option'; return }

my %refused_setting = (
  get_credentials       => $COMMAND,
  get_community         => $COMMAND,
  hooks                 => [{ type => 'exec', event => 'discover', with => { cmd => $COMMAND } }],
  device_auth           => [{ tag => 'x', driver => 'cli', ssh_master_opts => [$COMMAND] }],
  net_snmp_options      => { MibDirs => ['placeholder'] },
  mibhome               => 'placeholder',
  mibdirs               => ['placeholder'],
  rancid                => { rancid_cvsroot => 'placeholder' },
  graph                 => { graph_layout => $COMMAND },
  worker_plugins        => ['+Placeholder::Plugin::Discover'],
  extra_worker_plugins  => ['+Placeholder::Plugin::Discover'],
  python_worker_plugins => ['discover.placeholder'],
  extra_python_worker_plugins => ['discover.placeholder'],
  extra_python_worker_package_namespace => 'placeholder',
  plugins               => { DBIC => { netdisco => { schema_class => 'Placeholder' } } },
  engines               => { JSON => { 'main::engine_option' => 'placeholder' } },
  map {($_ => 'placeholder')} qw/logger log_file log_path serializer session template
                                 confdir envdir environment/,
);

# override_is_refused

ok override_is_refused($_), "override_is_refused__${_}__is_true"
  for sort keys %refused_setting;

ok !override_is_refused($_), "override_is_refused__${_}__is_false"
  for qw/dns ignore_interfaces snmptimeout snmpver bulkwalk_off discover_no
         device_auth_tag_hint host_groups workers log ticket
         a_site_plugin_setting HOOKS/;

ok !override_is_refused($_), 'override_is_refused__no_name__is_false'
  for undef, q{};

# refused_overrides

sub refusal { return App::Netdisco::Backend::Job->refused_overrides({@_}) }

my $override = $json->encode({ get_credentials => $COMMAND });
# without its padding, as "=" in a list makes the stored text read as name=value
(my $encoded = encode_base64($override, '')) =~ s/=+$//;

my %refused_form = (
  json             => $override,
  with             => qq{{"value":"x","with":$override}},
  with_string      => $json->encode({ value => 'x', with => $override }),
  with_key_value   => $json->encode({ value => 'x', with => "get_credentials=$COMMAND" }),
  key_value        => "get_credentials=$COMMAND",
  base64           => $encoded,
  beside_harmless  => "ticket=1234,get_credentials=$COMMAND",
  dictionary       => { value => 'x', with => { get_credentials => $COMMAND } },
  # the queue stores each of these as text that the backend parses
  list_of_one      => [$encoded],
  split_over_list  => [substr($encoded, 0, 10), substr($encoded, 10)],
  nested_list      => [[$encoded]],
  commas_in_list   => ["a=1,get_credentials=$COMMAND,b=2"],
  no_name_in_list  => ["=1,get_credentials=$COMMAND,b=2"],
  json_before_nul  => "$override\0x",
  base64_before_nul => "$encoded\0x",
  list_before_nul  => ["$encoded\0x"],
);

foreach my $form (sort keys %refused_form) {
  my $value = $refused_form{$form};
  my $before = $json->allow_nonref->encode($value);

  like refusal(action => 'discover', extra => $value), qr/not override: get_credentials\./,
    "refused_overrides__${form}_in_extra__names_the_setting";
  like refusal(action => 'discover', subaction => $value), qr/not override: get_credentials\./,
    "refused_overrides__${form}_in_subaction__names_the_setting";
  like refusal(action => 'cf_owner', port => $value), qr/not override: get_credentials\./,
    "refused_overrides__${form}_in_port_of_custom_field_job__names_the_setting";
  unlike refusal(action => 'discover', extra => $value), qr/\Q$COMMAND\E/,
    "refused_overrides__${form}__leaves_the_value_out_of_the_message";
  is $json->encode($value), $before,
    "refused_overrides__${form}__leaves_the_job_alone";
}

like refusal(action => 'discover', port => 'mibhome=x', extra => 'hooks=x,ticket=1'),
  qr/not override: hooks, mibhome\./,
  'refused_overrides__settings_in_port_and_extra__names_both';
like refusal(action => 'discover', extra => q{}, subaction => $override),
  qr/get_credentials/,
  'refused_overrides__empty_extra__reads_the_subaction_as_the_queue_does';

# a list this deep names no setting, however the queue stores it
my @harmless_deep_lists = (
  [[['x']]], ['x', [['x']]], [[['x']], 'x'], [[[['x']]]], [[['x', undef], []], [['a=1']]],
);

# a custom field keeps its value as data, whatever it holds
my $custom_field_list = [[[$encoded]], [['x']]];

foreach my $list (@harmless_deep_lists) {
  my $text = $json->encode($list);
  is refusal(action => 'discover', extra => $list), undef,
    "refused_overrides__deep_list_${text}_in_extra__returns_undef";
  is refusal(action => 'cf_owner', port => $list), undef,
    "refused_overrides__deep_list_${text}_in_port__returns_undef";
}

my %accepted_spec = (
  nothing           => { action => 'discover' },
  log_message       => { action => 'delete', extra => 'replaced, see hooks and rancid' },
  ticket_number     => { action => 'delete', extra => 'ticket=1234' },
  dns               => { action => 'discover', extra => '{"dns":{"no":[]}}' },
  snmptimeout       => { action => 'discover', extra => 'snmptimeout=1' },
  site_setting      => { action => 'discover', extra => '{"a_site_plugin":{"hooks":1}}' },
  json_boolean_port => { action => 'delete', port => JSON::PP::true() },
  plain_list        => { action => 'location', subaction => ['rack 1', undef, 'get_credentials'] },
  empty_list        => { action => 'location', subaction => [] },
  list_of_lists     => { action => 'location', subaction => [['rack 1', 'x'], ['rack 2', undef]] },
  mixed_list        => { action => 'location', subaction => ['rack 1', ['rack 2'], []] },
  deep_list_as_text => { action => 'location', subaction => '[[["rack 1"]]]' },
  deep_custom_field => { action => 'cf_owner', port => 'Gi1/0/1', extra => $custom_field_list },
  list_of_harmless  => { action => 'location', subaction => [encode_base64('{"snmptimeout":1}', ''), ''] },
  name_after_nul    => { action => 'discover', extra => "note\0get_credentials=x" },
  plain_port        => { action => 'portcontrol', port => 'Gi1/0/1', subaction => 'down-other' },
  custom_field_port => { action => 'cf_owner', port => 'a=b', extra => 'someone' },
  custom_field_text => { action => 'cf_owner', port => 'Gi1/0/1', extra => $override },
  name_in_a_value   => { action => 'discover', extra => '{"value":"hooks=x","with":{"snmptimeout":1}}' },
);

is refusal(%{ $accepted_spec{$_} }), undef,
  "refused_overrides__${_}__returns_undef" for sort keys %accepted_spec;

# the backend, from the columns of a job row

*App::Netdisco::Util::ManagedConfig::_read_config_version = sub { die "no database\n" };

my %original = map {($_ => setting($_))}
  (keys %refused_setting, qw/dns ignore_interfaces snmptimeout/);

sub apply_for {
  my %columns = @_;
  config->{$_} = $original{$_} for keys %original;
  @reached = ();
  my $job = App::Netdisco::Backend::Job->new({
    job => 42, device => '192.0.2.1', action => 'discover', %columns });
  eval { $job->apply_config_overrides; 1 } or return $@;
  return 'applied';
}

my %web = (username => 'someone', userip => '192.0.2.10');

foreach my $name (sort keys %refused_setting) {
  local $watching = 1;
  my $value = $json->encode({ snmptimeout => 1, $name => $refused_setting{$name} });

  like apply_for(%web, subaction => $value), qr/not override: \Q$name\E\./,
    "apply_config_overrides__web_job_overrides_${name}__dies_naming_it";
  is_deeply setting($name), $original{$name},
    "apply_config_overrides__web_job_overrides_${name}__leaves_the_setting_alone";
  is setting('snmptimeout'), $original{snmptimeout},
    "apply_config_overrides__web_job_overrides_${name}__applies_nothing_else";
  is_deeply \@reached, [],
    "apply_config_overrides__web_job_overrides_${name}__reaches_nothing";
}

{
  local $watching = 1;
  like apply_for(%web, username => undef, subaction => $override), qr/get_credentials/,
    'apply_config_overrides__web_job_without_a_username__dies';
  like apply_for(%web, port => 'snmptimeout=1', subaction => $override), qr/get_credentials/,
    'apply_config_overrides__harmless_port_and_refused_subaction__dies';
  is setting('snmptimeout'), $original{snmptimeout},
    'apply_config_overrides__harmless_port_and_refused_subaction__applies_neither';
  is_deeply \@reached, [],
    'apply_config_overrides__harmless_port_and_refused_subaction__reaches_nothing';
  # the text that PostgreSQL holds for a list. for a deep one this is the check
  # that decides, as the route may have read the list differently
  foreach my $stored (qq({"$encoded"}), qq({{"$encoded"}}), qq({{{"$encoded"}}})) {
    like apply_for(%web, subaction => $stored), qr/not override: get_credentials\./,
      "apply_config_overrides__stored_list_${stored}__dies";
    is setting('get_credentials'), $original{get_credentials},
      "apply_config_overrides__stored_list_${stored}__leaves_the_setting_alone";
    is_deeply \@reached, [],
      "apply_config_overrides__stored_list_${stored}__reaches_nothing";
  }

  # a list in value is written back as JSON, with the engine options in force
  my $engines = $json->encode({ snmptimeout => 1, engines => $refused_setting{engines} });
  like apply_for(%web, action => 'stats', port => $engines, subaction => '{"value":["x"]}'),
    qr/not override: engines\./,
    'apply_config_overrides__engines_in_port_and_list_in_subaction__dies';
  is setting('snmptimeout'), $original{snmptimeout},
    'apply_config_overrides__engines_in_port_and_list_in_subaction__applies_nothing';
  is_deeply \@reached, [],
    'apply_config_overrides__engines_in_port_and_list_in_subaction__reaches_nothing';
}

is apply_for(%web, action => 'delete', subaction => 'ticket=1234'), 'applied',
  'apply_config_overrides__web_delete_job_with_ticket_number__is_accepted';
is apply_for(%web, action => 'location', subaction => '{{{"x"}}}'), 'applied',
  'apply_config_overrides__web_job_with_harmless_stored_deep_list__is_accepted';
is apply_for(%web, subaction =>
    '{"dns":{"max_outstanding":7},"ignore_interfaces":["x"],"snmptimeout":9000000,"a_site_plugin":{"x":1}}'),
  'applied', 'apply_config_overrides__web_job_with_other_settings__is_accepted';
is setting('dns')->{max_outstanding}, 7,
  'apply_config_overrides__web_job_with_dns__applies_it';
is_deeply setting('ignore_interfaces'), ['x'],
  'apply_config_overrides__web_job_with_ignore_interfaces__applies_it';
is setting('snmptimeout'), 9000000,
  'apply_config_overrides__web_job_with_snmptimeout__applies_it';
is_deeply setting('a_site_plugin'), { x => 1 },
  'apply_config_overrides__web_job_with_site_setting__applies_it';

my %backend_job = (
  # netdisco-do, with and without --enqueue
  netdisco_do => { username => 'operator' },
  scheduled   => {},
);

foreach my $kind (sort keys %backend_job) {
  my $hooks = $json->encode({ get_credentials => $COMMAND, hooks => $refused_setting{hooks} });
  is apply_for(%{ $backend_job{$kind} }, subaction => $hooks), 'applied',
    "apply_config_overrides__${kind}_job__is_accepted";
  is setting('get_credentials'), $COMMAND,
    "apply_config_overrides__${kind}_job__applies_get_credentials";
  is_deeply setting('hooks'), $refused_setting{hooks},
    "apply_config_overrides__${kind}_job__applies_hooks";
}

config->{$_} = $original{$_} for keys %original;

# the routes

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

package FakeSchema;
sub new       { return bless {}, $_[0] }
sub txn_do    { return $_[1]->() }
sub resultset { return $_[0] }
sub create    { return 1 }

package main;

my (@roles, @queued);

*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return ($_[1] eq 'goodtoken' ? FakeUser->new('apiuser') : undef);
};
# the login itself reads the user, which is not what is watched here
*App::Netdisco::Web::AuthN::credential_stamp = sub { return 'unchanged' };
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub {
  return FakeUser->new($_[1]);
};
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? @roles : [@roles] };

foreach my $package (qw/AdminTask PortControl API::Queue API::Objects/) {
  no strict 'refs';
  *{"App::Netdisco::Web::${package}::jq_insert"} = sub {
    push @queued, (ref $_[0] eq 'ARRAY' ? @{ $_[0] } : $_[0]);
    return 1;
  };
}
*App::Netdisco::Web::AdminTask::schema   = sub { return FakeSchema->new };
*App::Netdisco::Web::PortControl::schema = sub { return FakeSchema->new };

# Dancer::Handler resets the cookie jar at the start of every request and
# Dancer::Test does not, so without this one request's session would
# authenticate the next.
sub request_for {
  my ($method, $path, $options) = @_;
  Dancer::Cookies->init;
  @queued = @reached = ();
  return dancer_response($method => $path, $options);
}

sub web_request {
  my ($path, %params) = @_;
  # X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
  local $ENV{REMOTE_ADDR} = '127.0.0.1';
  set trust_x_remote_user => 1;
  @roles = ('admin', 'port_control');
  # Dancer::Test drops a dashed name from its headers argument before the
  # request is built (see xt/57), so the XHR marker goes in the environment
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  return request_for(POST => $path, {
    headers => [ 'X-REMOTE_USER' => 'someone' ], params => \%params });
}

sub api_request {
  my ($method, $path, $body) = @_;
  # a trusted remote user header, absent here, would send the API to '/'
  set trust_x_remote_user => 0;
  @roles = ('api', 'api_admin', 'port_control');
  return request_for($method => $path, {
    headers => [ 'Authorization' => 'goodtoken',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => $body,
  });
}

sub queue_jobs { return api_request(POST => '/api/v1/queue/jobs', $json->encode([@_])) }

my %DEVICE = (device => '192.0.2.1');
my $OBJECT = '/api/v1/object/device/192.0.2.1';

# each takes the text that may hold the override
my %route = (
  admin_action_extra => sub { web_request('/ajax/control/admin/delete', %DEVICE, extra => $_[0]) },
  admin_action_port  => sub { web_request('/ajax/control/admin/discover', %DEVICE, port => $_[0]) },
  admin_form         => sub { web_request('/admin/macsuck', %DEVICE, extra => $_[0]) },
  discover_form      => sub { web_request('/admin/discodevs', %DEVICE, extra => $_[0]) },
  portcontrol_port   => sub { web_request('/ajax/portcontrol', %DEVICE, field => 'c_port', action => 'down', port => $_[0]) },
  # a VLAN, as a name, location or contact is carried as text (xt/102)
  portcontrol_value  => sub { web_request('/ajax/portcontrol', %DEVICE, field => 'c_pvid', port => 'Gi1/0/1', value => $_[0]) },
  queue_api_extra    => sub { queue_jobs({ %DEVICE, action => 'arpnip', extra => $_[0] }) },
  queue_api_port     => sub { queue_jobs({ %DEVICE, action => 'cf_owner', port => $_[0] }) },
  nodes_api_body     => sub { api_request(PUT => "$OBJECT/nodes", $_[0]) },
  arps_api_body      => sub { api_request(PUT => "$OBJECT/arps", $_[0]) },
);

foreach my $name (sort keys %route) {
  foreach my $setting (sort keys %refused_setting) {
    local $watching = 1;
    my $res = $route{$name}->($json->encode({ $setting => $refused_setting{$setting} }));
    is $res->status, 403, "${name}__overrides_${setting}__is_refused";
    is scalar @queued, 0, "${name}__overrides_${setting}__queues_nothing";
    is_deeply \@reached, [], "${name}__overrides_${setting}__reaches_nothing";
    # outside the API, Dancer shows its own text for an error
    like $res->content, qr/not override: \Q$setting\E\./,
      "${name}__overrides_${setting}__names_the_setting" if $name =~ m/_api_/;
  }

  $route{$name}->('Gi1/0/1');
  is_deeply [map { $_->{userip} } @queued], ['127.0.0.1'],
    "${name}__request_with_no_address__records_loopback";

  next if $name =~ m/^portcontrol/; # xt/102 has the overrides an admin may send
  foreach my $text ('ticket=1234', '{"dns":{"no":[]},"snmptimeout":9000000}') {
    my $res = $route{$name}->($text);
    is scalar @queued, 1, "${name}__sends_${text}__queues_the_job"
      or diag $res->status, ' ', $res->content;
    is_deeply [grep { defined and $_ eq $text } map { @$_{qw/port extra subaction/} } @queued],
      [$text], "${name}__sends_${text}__queues_it_unchanged";
  }
}

# the queue stores a list, or text with a NUL in it, as other text
{
  local $watching = 1;
  my %stored_as_other_text = (
    list => ["a=1,get_credentials=$COMMAND,b=2"],
    base64_list => [$encoded],
    nul  => "$encoded\0x",
  );

  foreach my $kind (sort keys %stored_as_other_text) {
    foreach my $name (qw/admin_action_extra admin_action_port portcontrol_port
                         portcontrol_value queue_api_extra queue_api_port/) {
      my $res = $route{$name}->($stored_as_other_text{$kind});
      is $res->status, 403, "${name}__${kind}_holds_get_credentials__is_refused";
      is scalar @queued, 0, "${name}__${kind}_holds_get_credentials__queues_nothing";
    }
  }

  # a location is text for the device: a setting name in it is queued as text
  {
    @reached = ();
    my $res = web_request('/ajax/portcontrol', %DEVICE, field => 'location', value => $override);
    is $res->status, 200, 'portcontrol_location__text_names_get_credentials__is_accepted';
    is_deeply [ map { (App::Netdisco::Util::Configuration::split_params_to_config($_->{subaction}))[1] } @queued ],
      [undef], 'portcontrol_location__text_names_get_credentials__queues_no_override';
    is_deeply \@reached, [], 'portcontrol_location__text_names_get_credentials__reaches_nothing';
  }

  my $res = queue_jobs({ %DEVICE, action => 'arpnip' },
                       { %DEVICE, action => 'arpnip', extra => $override });
  is $res->status, 403, 'queue_api__second_job_overrides_get_credentials__is_refused';
  is scalar @queued, 0, 'queue_api__second_job_overrides_get_credentials__queues_neither';
  is_deeply \@reached, [], 'queue_api__second_job_overrides_get_credentials__reaches_nothing';
}

foreach my $list (['rack 1'], ['rack 1', undef], [['rack 1'], ['rack 2']], @harmless_deep_lists) {
  my $text = $json->encode($list);
  foreach my $field (qw/extra port/) {
    is $route{"queue_api_$field"}->($list)->status, 200, "queue_api_${field}__${text}__is_accepted";
    is_deeply [map { $_->{$field} } @queued], [$list],
      "queue_api_${field}__${text}__is_queued_unchanged";
  }
}

is queue_jobs({ %DEVICE, action => 'cf_owner', extra => $custom_field_list })->status, 200,
  'queue_api__deep_list_as_custom_field_value__is_accepted';
is_deeply [map { $_->{extra} } @queued], [$custom_field_list],
  'queue_api__deep_list_as_custom_field_value__is_queued_unchanged';

# a node list is data, not settings
my $nodes = '[{"mac":"00:00:5e:00:53:01","port":"Gi1/0/1","vlan":1}]';
is api_request(PUT => "$OBJECT/nodes", $nodes)->status, 200,
  'nodes_api__list_of_nodes__is_accepted';
is_deeply [map { $_->{subaction} } @queued], [$nodes],
  'nodes_api__list_of_nodes__is_queued_unchanged';

# jq_insert writes a custom field edit itself, so its port is never settings
set _inline_actions => ['cf_owner'];
is web_request('/ajax/portcontrol', %DEVICE, field => 'cf_owner',
               port => 'a=b', value => 'someone')->status, 200,
  'portcontrol__custom_field_of_a_port_named_like_a_setting__is_accepted';
is queue_jobs({ %DEVICE, action => 'cf_owner', port => 'a=b', extra => 'someone' })->status, 200,
  'queue_api__custom_field_of_a_port_named_like_a_setting__is_accepted';

# the client address, through the middleware that bin/netdisco-web-fg installs

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';

my @form = ('Content-Type' => 'application/x-www-form-urlencoded',
            'X-REMOTE_USER' => 'someone', 'X-Requested-With' => 'XMLHttpRequest');
my @api  = ('Content-Type' => 'application/json', 'Accept' => 'application/json',
            'Authorization' => 'goodtoken');

my %queueing_request = (
  admin_action   => [POST => '/ajax/control/admin/macsuck', \@form, 'device=192.0.2.1'],
  admin_renumber => [POST => '/ajax/control/admin/renumber', \@form, 'device=192.0.2.1&newip=192.0.2.2'],
  portcontrol    => [POST => '/ajax/portcontrol', \@form, 'device=192.0.2.1&field=location&value=x'],
  queue_api      => [POST => '/api/v1/queue/jobs', \@api, '[{"device":"192.0.2.1","action":"macsuck"}]'],
  nodes_api      => [PUT => "$OBJECT/nodes", \@api, $nodes],
  arps_api       => [PUT => "$OBJECT/arps", \@api, '[]'],
);

sub recorded_address {
  my ($name, $peer, $forwarded) = @_;
  my ($method, $path, $headers, $body) = @{ $queueing_request{$name} };
  @roles = ('admin', 'port_control', 'api', 'api_admin');
  set trust_x_remote_user => ($headers == \@form ? 1 : 0);
  set trusted_proxies => ['127.0.0.1', '192.0.2.20']; # the header counts only from these
  @queued = ();

  my $env = HTTP::Request->new($method, $path, [@$headers,
    'Content-Length' => length $body,
    (defined $forwarded ? ('X-Forwarded-For' => $forwarded) : ())], $body)->to_psgi;
  $env->{REMOTE_ADDR} = $peer; # undef is how a UNIX socket client arrives
  $app->($env);

  return (scalar @queued == 1 ? $queued[0]->{userip} : 'not one job');
}

foreach my $name (sort keys %queueing_request) {
  is recorded_address($name, '192.0.2.20', '192.0.2.30'), '192.0.2.30',
    "${name}__forwarded_header_names_an_address__records_it";
  # the form requests log in by a header that only a listed proxy may send
  is recorded_address($name, '198.51.100.9', '192.0.2.30'), '198.51.100.9',
    "${name}__forwarded_header_from_an_unlisted_peer__records_the_peer"
    if $queueing_request{$name}->[2] == \@api;
  is recorded_address($name, '192.0.2.20', '192.0.2.30,'), '192.0.2.30',
    "${name}__forwarded_header_ends_in_a_comma__records_the_address_in_it";
  is recorded_address($name, '192.0.2.20', 'nothing,'), '192.0.2.20',
    "${name}__forwarded_header_holds_no_address__records_the_peer";
  is recorded_address($name, undef, 'nothing,'), '127.0.0.1',
    "${name}__forwarded_header_holds_no_address_on_a_unix_socket__records_loopback";
  is recorded_address($name, undef), '127.0.0.1',
    "${name}__unix_socket__records_loopback";
}

{
  my $address = recorded_address('queue_api', '192.0.2.20', '192.0.2.30,');
  local $watching = 1;
  like apply_for(username => 'someone', userip => $address, subaction => $override),
    qr/not override: get_credentials\./,
    'apply_config_overrides__job_queued_with_a_comma_ended_header__dies';
  is_deeply \@reached, [],
    'apply_config_overrides__job_queued_with_a_comma_ended_header__reaches_nothing';
}

done_testing;
