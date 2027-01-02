#!/usr/bin/env perl

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

# A job's port and subaction may carry configuration overrides, which the job
# applies before it runs. Only an admin may set configuration, so the two
# routes open to port_control users refuse any job that carries overrides.
# /ajax/portcontrol refuses an admin's too, because the port name and value
# it is sent may be text that a device reported.
#
# A port name, location or contact is text for the device. Except from the
# device pages, one such as "Studio=A" was read as an override of a setting
# called Studio, which left no text, so the field on the device was emptied.
#
# Only the DB edges are faked: the user, its roles, the device role check,
# the port log row and the queue insert. The routes, the role checks and the
# parser are the real ones.

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Backend::Job;
use App::Netdisco::Util::Configuration 'split_params_to_config';
use MIME::Base64 'encode_base64';
use Encode qw(encode_utf8);
use JSON::PP ();
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

my $override = '{"value":"Gi1/0/1","with":{"snmptimeout":true}}';

# no overrides as a whole, but the text before the null character has some,
# and that is all the database keeps
my $cut_pairs = "value=Gi1/0/1,snmptimeout=1\0,";
my $cut_json  = $override . "\0x";

# split_params_to_config

{
  my $before = setting('snmptimeout');
  my ($value, $overrides) = split_params_to_config($override);
  is $value, 'Gi1/0/1',
    'split_params_to_config__value_with_overrides__returns_the_value';
  is_deeply [keys %{ $overrides || {} }], ['snmptimeout'],
    'split_params_to_config__value_with_overrides__returns_the_overrides';
  is setting('snmptimeout'), $before,
    'split_params_to_config__value_with_overrides__leaves_configuration_alone';

  my ($plain, $none) = split_params_to_config('Gi1/0/1');
  is $plain, 'Gi1/0/1',
    'split_params_to_config__plain_value__returns_it_unchanged';
  ok !$none, 'split_params_to_config__plain_value__returns_no_overrides';
}

# carries_config_overrides

sub carries { App::Netdisco::Backend::Job->carries_config_overrides({@_}) }

ok carries(action => 'portcontrol', port => $override),
  'carries_config_overrides__override_in_port__is_true';
ok carries(action => 'portcontrol', port => 'Gi1/0/1', subaction => $override),
  'carries_config_overrides__override_in_subaction__is_true';
ok !carries(action => 'portcontrol', port => 'GigabitEthernet1/0/1',
            subaction => 'up'),
  'carries_config_overrides__plain_port_and_status__is_false';
ok !carries(action => 'portname', port => 'Port 1.2',
            subaction => 'uplink to core'),
  'carries_config_overrides__port_name_with_spaces__is_false';
ok carries(action => 'portcontrol', port => 'Gi1/0/1',
           subaction => 'snmptimeout=1-other'),
  'carries_config_overrides__key_value_form_in_subaction__is_true';
ok carries(action => 'portname', port => 'Gi1/0/1',
           subaction => encode_base64('{"snmptimeout":true}', '')),
  'carries_config_overrides__base64_override_in_subaction__is_true';
ok carries(action => 'discover', extra => '{"with":{"snmptimeout":1}}'),
  'carries_config_overrides__override_in_extra__is_true';
ok carries(action => 'cf_owner', port => $override),
  'carries_config_overrides__override_in_port_of_custom_field_job__is_true';
ok !carries(action => 'cf_owner', port => 'Gi1/0/1',
            subaction => '{"with":{"snmptimeout":true}}'),
  'carries_config_overrides__subaction_of_custom_field_job__is_false';

foreach my $cut ($cut_pairs, $cut_json) {
  ok !(split_params_to_config($cut))[1],
    'split_params_to_config__overrides_before_a_null__returns_no_overrides';
  ok carries(action => 'portcontrol', port => $cut),
    'carries_config_overrides__null_in_port__is_true';
  ok carries(action => 'portname', port => 'Gi1/0/1', subaction => $cut),
    'carries_config_overrides__null_in_subaction__is_true';
  ok carries(action => 'discover', extra => $cut),
    'carries_config_overrides__null_in_extra__is_true';
  ok carries(action => 'cf_owner', port => $cut),
    'carries_config_overrides__null_in_port_of_custom_field_job__is_true';
}

foreach my $reference (['snmptimeout=1'], { with => { snmptimeout => 1 } }) {
  my $type = ref $reference;
  ok carries(action => 'portcontrol', port => $reference),
    "carries_config_overrides__${type}_in_port__is_true";
  ok carries(action => 'portname', port => 'Gi1/0/1', subaction => $reference),
    "carries_config_overrides__${type}_in_subaction__is_true";
  ok carries(action => 'discover', extra => $reference),
    "carries_config_overrides__${type}_in_extra__is_true";
}
ok !carries(action => 'cf_owner', port => 'Gi1/0/1', extra => ['a', 'b']),
  'carries_config_overrides__list_in_extra_of_custom_field_job__is_false';
ok !carries(action => 'location'),
  'carries_config_overrides__no_port_or_subaction__is_false';

foreach my $plain ('down-other', 'bounce-other', 'core uplink', '') {
  ok !carries(action => 'portcontrol', port => 'Gi1/0/1', subaction => $plain),
    "carries_config_overrides__plain_value_'${plain}'__is_false";
}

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

my @roles;
my @queued;

no warnings 'redefine';
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return ($_[1] eq 'goodtoken' ? FakeUser->new('apiuser') : undef);
};
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub {
  return FakeUser->new($_[1]);
};
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? @roles : [@roles] };
*App::Netdisco::Web::PortControl::schema    = sub { return FakeSchema->new };
# the device role check passes, so only the override check can refuse
*App::Netdisco::Web::PortControl::device_acl_by_role_check = sub { return 1 };
*App::Netdisco::Web::PortControl::jq_insert = sub { push @queued, @_; return 1 };
*App::Netdisco::Web::API::Queue::jq_insert  = sub { push @queued, @{$_[0]}; return 1 };

set trust_x_remote_user => 1;
# X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
$ENV{REMOTE_ADDR} = '127.0.0.1';

# Dancer::Handler resets the cookie jar at the start of every request and
# Dancer::Test does not, so without this one request's session would
# authenticate the next.
sub fresh_request { Dancer::Cookies->init; return dancer_response(@_) }

sub portcontrol {
  my %params = @_;
  @queued = ();
  # Dancer::Test drops a dashed name from its headers argument before the
  # request is built (see xt/57), so the XHR marker goes in the environment
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  return fresh_request(POST => '/ajax/portcontrol', {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { device => '192.0.2.1', field => 'c_port',
                 action => 'down', %params },
  });
}

sub queue_jobs {
  my $jobs = shift;
  @queued = ();
  return fresh_request(POST => '/api/v1/queue/jobs', {
    headers => [ 'Authorization' => 'goodtoken',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => $jobs,
  });
}

sub is_refused {
  my ($situation, %params) = @_;
  my $res = portcontrol(%params);
  is $res->status, 403, "portcontrol__${situation}__is_refused";
  is scalar @queued, 0, "portcontrol__${situation}__queues_nothing";
}

@roles = ('port_control');

my $res = portcontrol(port => $override);
is $res->status, 403,
  'portcontrol__port_control_user_sends_override_in_port__is_refused';
is scalar @queued, 0,
  'portcontrol__port_control_user_sends_override__queues_nothing';

$res = portcontrol(port => 'Gi1/0/1', action => 'snmptimeout=1');
is $res->status, 403,
  'portcontrol__port_control_user_sends_override_in_action__is_refused';
is scalar @queued, 0,
  'portcontrol__port_control_user_sends_override_in_action__queues_nothing';

$res = portcontrol(port => 'Gi1/0/1');
is $res->status, 200, 'portcontrol__port_control_user_sends_plain_port__is_accepted';
is scalar @queued, 1, 'portcontrol__port_control_user_sends_plain_port__queues_the_job';

sub queued_value {
  my ($value, $overrides) = split_params_to_config($queued[0]{subaction});
  return { value => $value, overrides => $overrides };
}

foreach my $role ('port_control', 'admin') {
  @roles = ($role);

  is_refused("${role}_sends_override_in_port", port => $override);
  is_refused("${role}_sends_pairs_cut_by_null_in_port", port => $cut_pairs);
  is_refused("${role}_sends_json_cut_by_null_in_port", port => $cut_json);
  is_refused("${role}_sends_list_in_port", port => ['snmptimeout=1', 'Gi1/0/1']);
  is_refused("${role}_sends_null_in_action",
    port => 'Gi1/0/1', action => "snmptimeout=1\0,");

  foreach my $field (qw/c_name c_pvid location contact/) {
    my @target = (field => $field, ($field =~ m/^c_/ ? (port => 'Gi1/0/1') : ()));
    # a name, location or contact is text for the device, so it is carried as
    # that text and no override; a VLAN is not text
    if ($field eq 'c_pvid') {
      is_refused("${role}_sends_override_in_${field}",
        @target, value => 'snmptimeout=1');
    }
    else {
      foreach my $text ('snmptimeout=1', 'Studio=A', 'Floor=2,Rack=B', "Caf\x{e9}=1") {
        $res = portcontrol(@target, value => encode_utf8($text));
        is $res->status, 200, "portcontrol__${role}_sends_${text}_in_${field}__is_accepted";
        is_deeply queued_value(), { value => $text, overrides => undef },
          "portcontrol__${role}_sends_${text}_in_${field}__queues_the_text";
      }
    }
    is_refused("${role}_sends_null_in_${field}",
      @target, value => "snmptimeout=1\0,");
    is_refused("${role}_sends_list_in_${field}",
      @target, value => ['snmptimeout=1', 'x']);
  }

  $res = portcontrol(port => 'Gi1/0/1', field => 'c_name', value => 'uplink to core');
  is $res->status, 200, "portcontrol__${role}_sends_plain_name__is_accepted";
  is $queued[0]->{subaction}, 'uplink to core',
    "portcontrol__${role}_sends_plain_name__queues_the_name";
}

{
  my $before = setting('_inline_actions');
  set _inline_actions => ['cf_owner'];

  @roles = ('admin');
  $res = portcontrol(port => 'a=b', field => 'cf_owner', value => 'rack=12');
  is $res->status, 200,
    'portcontrol__admin_edits_custom_field_of_port_named_like_override__is_accepted';

  @roles = ('port_control');
  is_refused('port_control_user_sends_null_in_custom_field_port',
    port => $cut_pairs, field => 'cf_owner', value => 'someone');

  set _inline_actions => $before;
}

# a trusted remote user header, absent here, would send the API to '/'
set trust_x_remote_user => 0;
@roles = ('api', 'port_control');

$res = queue_jobs(qq{[{"action":"cf_owner","device":"192.0.2.1","port":${\ JSON::PP->new->encode($override)}}]});
is $res->status, 403,
  'queue_jobs__port_control_user_sends_override_in_custom_field_port__is_refused';
like $res->content, qr/configuration overrides/i,
  'queue_jobs__port_control_user_sends_override__says_why';
is scalar @queued, 0, 'queue_jobs__port_control_user_sends_override__queues_nothing';

my %unsafe_port = (
  pairs_cut_by_null => $cut_pairs,
  json_cut_by_null  => $cut_json,
  list              => ['snmptimeout=1'],
);
foreach my $kind (sort keys %unsafe_port) {
  # two jobs, because a custom field job sent alone is not queued
  my $job = { action => 'cf_owner', device => '192.0.2.1', port => $unsafe_port{$kind} };
  $res = queue_jobs(JSON::PP->new->encode([$job, $job]));
  is $res->status, 403,
    "queue_jobs__port_control_user_sends_${kind}_in_custom_field_port__is_refused";
  is scalar @queued, 0,
    "queue_jobs__port_control_user_sends_${kind}_in_custom_field_port__queues_nothing";
}

@roles = ('api', 'api_admin');

$res = queue_jobs(qq{[{"action":"discover","device":"192.0.2.1","extra":"snmptimeout=1"}]});
is $res->status, 200, 'queue_jobs__api_admin_sends_override__is_accepted';
is scalar @queued, 1, 'queue_jobs__api_admin_sends_override__queues_the_job';

# the text that the backend would write to the device for the queued job
sub written_text {
  my $job = App::Netdisco::Backend::Job->new({ job => 1, userip => '192.0.2.9',
    action => $queued[0]->{action}, port => $queued[0]->{port},
    subaction => $queued[0]->{extra} });
  $job->apply_config_overrides;
  return $job->subaction;
}

*App::Netdisco::Util::ManagedConfig::_refresh = sub { return };
*App::Netdisco::Web::AdminTask::schema    = sub { return FakeSchema->new };
*App::Netdisco::Web::AdminTask::jq_insert = sub { push @queued, @{$_[0]}; return 1 };

foreach my $action (qw/portname location contact/) {
  my $send = sub { queue_jobs(JSON::PP->new->utf8->encode([{ action => $action,
    device => '192.0.2.1', port => 'Gi1/0/1', extra => $_[0] }])) };

  foreach my $text ('Studio=A', 'Floor=2,Rack=B', "Caf\x{e9}=1") {
    $send->($text);
    is written_text(), $text, encode_utf8("queue_jobs__${action}_is_${text}__writes_the_text");
  }
  is setting('Studio'), undef, "queue_jobs__${action}_is_pairs__sets_no_configuration";

  my $before = setting('snmptimeout');
  $send->('value=core,snmptimeout=4321');
  is written_text(), 'core', "queue_jobs__${action}_has_override__writes_the_value";
  is setting('snmptimeout'), 4321, "queue_jobs__${action}_has_override__applies_it";
  set snmptimeout => $before;

  is $send->('get_credentials=x')->status, 403,
    "queue_jobs__${action}_names_refused_setting__is_refused";
}

{
  set trust_x_remote_user => 1;
  @roles = ('admin');
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  fresh_request(POST => '/ajax/control/admin/location', {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { device => '192.0.2.1', extra => 'Studio=A' } });
  is written_text(), 'Studio=A', 'admin_task__location_is_pairs__writes_the_text';
}

done_testing;
