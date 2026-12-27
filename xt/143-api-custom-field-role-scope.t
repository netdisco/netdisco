#!/usr/bin/env perl

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

# A port_control user may update custom fields through the API, but the
# custom field is written straight to the device row as the job is queued,
# with no worker check phase to scope it. From #1691 the web route for the
# same edit (/ajax/portcontrol) refuses a device outside the user's port
# control role, so the API must make the same device check or a scoped user
# could write custom fields on any device by calling it instead.
#
# A custom field of a port is scoped to the ports of the role, and a field that
# an access rule reads is for admins, on both routes.
#
# Only the DB edges are faked: the user, its roles, the device, the port, the
# port log row and the queue insert. The routes, the role checks and the device
# check are the real ones.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; delete $ENV{ND2_DO_FORCE} }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

package FakeUser;
sub new { my ($c, %a) = @_; return bless { username => 'someone', port_control => 1, admin => 0, portctl_roles => [], %a }, $c }
sub username     { $_[0]->{username} }
sub port_control { $_[0]->{port_control} }
sub admin        { $_[0]->{admin} }
sub portctl_roles { $_[0]->{portctl_roles} }

package FakeDevice;
sub ip         { $_[0]->{ip} }
sub in_storage { 1 }

package FakePort;
sub ip   { $_[0]->{ip} }
sub port { $_[0]->{port} }

package FakeSchema;
sub new       { return bless {}, $_[0] }
sub txn_do    { return $_[1]->() }
sub resultset { return $_[0] }
sub create    { return 1 }

package main;

my @roles;
my @queued;
my $user;

no warnings 'redefine';
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return ($_[1] eq 'goodtoken' ? $user : undef);
};
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return $user };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return $user };
*App::Netdisco::Web::API::Queue::logged_in_user   = sub { return $user };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? @roles : [@roles] };
*App::Netdisco::Util::Port::get_device = sub { return bless { ip => $_[0] }, 'FakeDevice' };
*App::Netdisco::Web::API::Queue::jq_insert = sub { push @queued, @{$_[0]}; return 1 };
*App::Netdisco::Util::Port::get_port = sub {
  return ((bless { ip => $_[0] }, 'FakeDevice'), (bless { ip => $_[0], port => $_[1] }, 'FakePort'));
};
*App::Netdisco::Web::PortControl::schema         = sub { return FakeSchema->new };
*App::Netdisco::Web::PortControl::logged_in_user = sub { return $user };
*App::Netdisco::Web::PortControl::jq_insert      = sub { push @queued, @_; return 1 };
# the web route's error page does not carry the message
my $refusal;
my $send_error = \&App::Netdisco::Web::PortControl::send_error;
*App::Netdisco::Web::PortControl::send_error = sub { $refusal = $_[0]; goto &$send_error };

setting('portctl_by_role' => { leafonly => ['192.0.2.1'] });

# Dancer::Handler resets the cookie jar at the start of every request and
# Dancer::Test does not, so without this one request's session would
# authenticate the next.
sub queue_jobs {
  my $jobs = shift;
  @queued = ();
  Dancer::Cookies->init;
  return dancer_response(POST => '/api/v1/queue/jobs', {
    headers => [ 'Authorization' => 'goodtoken',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => $jobs,
  });
}

my $IN  = '{"action":"cf_owner","device":"192.0.2.1","subaction":"noc"}';
my $OUT = '{"action":"cf_owner","device":"192.0.2.99","subaction":"noc"}';

@roles = ('api', 'port_control');
$user  = FakeUser->new(portctl_roles => ['leafonly']);

my $res = queue_jobs("[$IN]");
is $res->status, 200, 'queue_jobs__scoped_user_on_a_device_in_the_role__is_accepted';
is scalar @queued, 1, 'queue_jobs__scoped_user_on_a_device_in_the_role__queues_the_job';

$res = queue_jobs("[$OUT]");
is $res->status, 403, 'queue_jobs__scoped_user_on_a_device_outside_the_role__is_refused';
is scalar @queued, 0, 'queue_jobs__scoped_user_on_a_device_outside_the_role__queues_nothing';

$res = queue_jobs("[$IN,$OUT]");
is $res->status, 403, 'queue_jobs__scoped_user_with_one_device_outside_the_role__is_refused';
is scalar @queued, 0, 'queue_jobs__scoped_user_with_one_device_outside_the_role__queues_none_of_them';

$res = queue_jobs('[{"action":"cf_owner","subaction":"noc"}]');
is $res->status, 403, 'queue_jobs__scoped_user_with_no_device__is_refused';
is scalar @queued, 0, 'queue_jobs__scoped_user_with_no_device__queues_nothing';

$user = FakeUser->new(portctl_roles => ['nosuchrole']);
$res = queue_jobs("[$IN]");
is $res->status, 403, 'queue_jobs__user_with_an_unknown_role__is_refused';

$user = FakeUser->new;
$res = queue_jobs("[$OUT]");
is $res->status, 200, 'queue_jobs__any_port_user__is_accepted_on_any_device';

# as on the web route, an admin is not scoped by a port control role
@roles = ('api', 'api_admin', 'port_control');
$user  = FakeUser->new(admin => 1, portctl_roles => ['leafonly']);
$res = queue_jobs("[$OUT]");
is $res->status, 200, 'queue_jobs__api_admin__is_not_scoped_by_the_role';

# a field that an access rule reads is for admins only.
# each request puts back the lists the web app began with, so change those
@roles = ('api', 'port_control');
$user  = FakeUser->new;
foreach my $case (['portctl_by_role', { 'cf:owner:noc' => 'port:.*' }],
                  ['portctl_by_role', { '192.0.2.1' => ['!cf:owner:noc'] }],
                  ['host_groups',     ['op:and', 'cf:owner:noc']]) {
  my ($name, $rule) = @$case;
  local $App::Netdisco::Util::ManagedConfig::YAML{$name} = { some => $rule };
  is queue_jobs("[$IN]")->status, 403, "queue_jobs__custom_field_read_by_${name}__is_refused";
}
setting('macsuck_no' => ['cf:owner:noc']);
is queue_jobs("[$IN]")->status, 403, 'queue_jobs__custom_field_read_by_macsuck_no__is_refused';
{
  no warnings 'once';
  local $App::Netdisco::Util::ManagedConfig::YAML{'portctl_by_role'} = { some => { 'location:lab' => 'port:.*' } };
  is queue_jobs('[{"action":"location","device":"192.0.2.1","subaction":"lab"}]')->status, 403,
    'queue_jobs__location_read_by_a_rule__is_refused';
}
setting('macsuck_no' => ['cf:owner2:noc', 'owner']);
is queue_jobs("[$IN]")->status, 200, 'queue_jobs__rule_on_another_field__does_not_refuse';
setting('macsuck_no' => []);

# a custom field of a port, for a role which names ports
my $PORT_ROLE = { portonly => { '192.0.2.1' => 'port:Gi1' } };
sub port_job { return qq({"action":"cf_owner","device":"192.0.2.1","port":"$_[0]","subaction":"noc"}) }
{
  local $App::Netdisco::Util::ManagedConfig::YAML{'portctl_by_role'} = $PORT_ROLE;
  $user = FakeUser->new(portctl_roles => ['portonly']);

  $res = queue_jobs('['. port_job('Gi1') .']');
  is $res->status, 200, 'queue_jobs__port_in_the_role__is_accepted';
  is scalar @queued, 1, 'queue_jobs__port_in_the_role__queues_the_job';

  $res = queue_jobs('['. port_job('Gi2') .']');
  is $res->status, 403, 'queue_jobs__port_outside_the_role__is_refused';
  like $res->content, qr/Port is outside your port control role/,
    'queue_jobs__port_outside_the_role__says_why';
  is scalar @queued, 0, 'queue_jobs__port_outside_the_role__queues_nothing';
}

# the web route for the same edits

set trust_x_remote_user => 1;
setting('_inline_actions' => ['cf_owner']);

sub portcontrol {
  my %params = @_;
  @queued = ();
  $refusal = '';
  Dancer::Cookies->init;
  # Dancer::Test drops a dashed name from its headers argument before the
  # request is built (see xt/57), so the XHR marker goes in the environment
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  # Dancer::Test has no peer address
  local $ENV{REMOTE_ADDR} = '127.0.0.1';
  return dancer_response(POST => '/ajax/portcontrol', {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { device => '192.0.2.1', field => 'cf_owner', value => 'noc', %params },
  });
}

@roles = ('port_control');
$user  = FakeUser->new(portctl_roles => ['leafonly']);

foreach my $field (qw/cf_owner location/) {
  (my $rule = "$field:noc") =~ s/^cf_/cf:/;

  $res = portcontrol(field => $field);
  is $res->status, 200, "portcontrol__${field}_read_by_no_rule__is_accepted";
  is scalar @queued, 1, "portcontrol__${field}_read_by_no_rule__queues_the_job";

  setting('skip_neighbors' => [$rule]);
  $res = portcontrol(field => $field);
  is $res->status, 403, "portcontrol__${field}_read_by_skip_neighbors__is_refused";
  like $refusal, qr/used in an access rule/,
    "portcontrol__${field}_read_by_skip_neighbors__says_why";
  is scalar @queued, 0, "portcontrol__${field}_read_by_skip_neighbors__queues_nothing";

  @roles = ('admin', 'port_control');
  is portcontrol(field => $field)->status, 200,
    "portcontrol__${field}_read_by_skip_neighbors__is_accepted_from_an_admin";
  @roles = ('port_control');
  setting('skip_neighbors' => []);
}

{
  local $App::Netdisco::Util::ManagedConfig::YAML{'portctl_by_role'} = $PORT_ROLE;
  $user = FakeUser->new(portctl_roles => ['portonly']);

  $res = portcontrol(port => 'Gi1');
  is $res->status, 200, 'portcontrol__custom_field_of_a_port_in_the_role__is_accepted';
  is scalar @queued, 1, 'portcontrol__custom_field_of_a_port_in_the_role__queues_the_job';

  $res = portcontrol(port => 'Gi2');
  is $res->status, 403, 'portcontrol__custom_field_of_a_port_outside_the_role__is_refused';
  like $refusal, qr/Port is outside your port control role/,
    'portcontrol__custom_field_of_a_port_outside_the_role__says_why';
  is scalar @queued, 0, 'portcontrol__custom_field_of_a_port_outside_the_role__queues_nothing';

  @roles = ('admin', 'port_control');
  is portcontrol(port => 'Gi2')->status, 200,
    'portcontrol__custom_field_of_a_port_outside_the_role__is_accepted_from_an_admin';
}

done_testing;
