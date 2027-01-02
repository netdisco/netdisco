#!/usr/bin/env perl

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

# A custom field's own settings decide where the pages offer it: editable, and
# the no and only lists, matched on the device for a device field and on the
# port for a port field. /ajax/portcontrol and the queue API follow the same
# lists for a user without the admin or api_admin role: a field on a device
# or port its lists leave out is not written, nor is a field that Netdisco
# fills itself (snmp_object). editable says what the pages offer and no more,
# so a field without it, or with editable: false, is still written, as the
# API documents.
#
# Only the DB edges are faked: the user, its roles, the device, the port and
# the queue insert. The routes are the real ones.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; delete $ENV{ND2_DO_FORCE} }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;
use JSON::PP ();

config->{logger} = 'null';

package FakeUser;
sub new          { return bless {}, $_[0] }
sub username     { 'someone' }
sub port_control { 1 }
sub admin        { 0 }
sub portctl_roles { [] }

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
my $user = FakeUser->new;

no warnings 'redefine';
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub { return $user };
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details   = sub { return $user };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return $user };
*App::Netdisco::Web::API::Queue::logged_in_user   = sub { return $user };
*App::Netdisco::Web::PortControl::logged_in_user  = sub { return $user };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? @roles : [@roles] };
*App::Netdisco::Util::Port::get_device = sub { return bless { ip => $_[0] }, 'FakeDevice' };
*App::Netdisco::Util::Port::get_port = sub {
  my $port = bless { ip => $_[0], port => $_[1] }, 'FakePort';
  return (wantarray ? ((bless { ip => $_[0] }, 'FakeDevice'), $port) : $port);
};
*App::Netdisco::Web::API::Queue::jq_insert   = sub { push @queued, @{$_[0]}; return 1 };
*App::Netdisco::Web::PortControl::schema     = sub { return FakeSchema->new };
*App::Netdisco::Web::PortControl::jq_insert  = sub { push @queued, @_; return 1 };
# the web route's error page does not carry the message
my $refusal;
my $send_error = \&App::Netdisco::Web::PortControl::send_error;
*App::Netdisco::Web::PortControl::send_error = sub { $refusal = $_[0]; goto &$send_error };

setting('custom_fields' => {
  device => [
    { name => 'unset' },
    { name => 'open',   editable => 1 },
    { name => 'closed', editable => 0 },
    { name => 'notone', editable => 1, no   => ['192.0.2.1'] },
    { name => 'onlytwo', editable => 1, only => ['192.0.2.2'] },
    # as Configuration.pm leaves an snmp_object field
    { name => 'collected', editable => 0, json_list => 1, snmp_object => 'sysName' },
  ],
  device_port => [
    { name => 'unset' },
    { name => 'open',   editable => 1 },
    { name => 'closed', editable => 0 },
    { name => 'notgi1', editable => 1, no   => ['port:Gi1'] },
    { name => 'onlygi2', editable => 1, only => ['port:Gi2'] },
  ],
});
setting('_inline_actions' => [ map {"cf_$_"} qw/unset open closed notone onlytwo collected notgi1 onlygi2/ ]);

# field, device, port, and whether a user without the admin role may write it
my @cases = (
  [ 'unset',   '192.0.2.1', undef, 1, 'device_field_without_editable' ],
  [ 'open',    '192.0.2.1', undef, 1, 'device_field_set_editable' ],
  [ 'closed',  '192.0.2.1', undef, 1, 'device_field_set_not_editable' ],
  [ 'collected', '192.0.2.1', undef, 0, 'device_field_with_snmp_object' ],
  [ 'notone',  '192.0.2.1', undef, 0, 'device_in_the_no_list_of_the_field' ],
  [ 'notone',  '192.0.2.2', undef, 1, 'device_outside_the_no_list_of_the_field' ],
  [ 'onlytwo', '192.0.2.1', undef, 0, 'device_outside_the_only_list_of_the_field' ],
  [ 'onlytwo', '192.0.2.2', undef, 1, 'device_in_the_only_list_of_the_field' ],
  [ 'unset',   '192.0.2.1', 'Gi1', 1, 'port_field_without_editable' ],
  [ 'open',    '192.0.2.1', 'Gi1', 1, 'port_field_set_editable' ],
  [ 'closed',  '192.0.2.1', 'Gi1', 1, 'port_field_set_not_editable' ],
  [ 'notgi1',  '192.0.2.1', 'Gi1', 0, 'port_in_the_no_list_of_the_field' ],
  [ 'notgi1',  '192.0.2.1', 'Gi2', 1, 'port_outside_the_no_list_of_the_field' ],
  [ 'onlygi2', '192.0.2.1', 'Gi1', 0, 'port_outside_the_only_list_of_the_field' ],
  [ 'onlygi2', '192.0.2.1', 'Gi2', 1, 'port_in_the_only_list_of_the_field' ],
  [ 'onlygi2', '192.0.2.1', '0', 0, 'port_called_0_outside_the_only_list_of_the_field' ],
);

# Dancer::Handler resets the cookie jar at the start of every request and
# Dancer::Test does not, so without this one request's session would
# authenticate the next.
sub queue_job {
  my ($field, $device, $port) = @_;
  @queued = ();
  Dancer::Cookies->init;
  return dancer_response(POST => '/api/v1/queue/jobs', {
    headers => [ 'Authorization' => 'goodtoken',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => JSON::PP->new->encode([ {
      action => "cf_$field", device => $device, subaction => 'noc',
      (defined $port ? (port => $port) : ()) } ]),
  });
}

sub portcontrol {
  my ($field, $device, $port) = @_;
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
    params  => { device => $device, field => "cf_$field", value => 'noc',
                 (defined $port ? (port => $port) : ()) },
  });
}

foreach my $case (@cases) {
  my ($field, $device, $port, $may_write, $name) = @$case;

  @roles = ('api', 'port_control');
  my $res = queue_job($field, $device, $port);
  if ($may_write) {
    is $res->status, 200, "queue_jobs__${name}__is_accepted";
    is scalar @queued, 1, "queue_jobs__${name}__queues_the_job";
  }
  else {
    is $res->status, 403, "queue_jobs__${name}__is_refused";
    like $res->content, qr/custom_fields/, "queue_jobs__${name}__names_the_setting";
    is scalar @queued, 0, "queue_jobs__${name}__queues_nothing";
  }

  @roles = ('api', 'api_admin', 'port_control');
  is queue_job($field, $device, $port)->status, 200, "queue_jobs__${name}__is_accepted_from_an_api_admin";
}

set trust_x_remote_user => 1;

foreach my $case (@cases) {
  my ($field, $device, $port, $may_write, $name) = @$case;

  @roles = ('port_control');
  my $res = portcontrol($field, $device, $port);
  if ($may_write) {
    is $res->status, 200, "portcontrol__${name}__is_accepted";
    is scalar @queued, 1, "portcontrol__${name}__queues_the_job";
  }
  else {
    is $res->status, 403, "portcontrol__${name}__is_refused";
    like $refusal, qr/custom_fields/, "portcontrol__${name}__names_the_setting";
    is scalar @queued, 0, "portcontrol__${name}__queues_nothing";
  }

  @roles = ('admin', 'port_control');
  is portcontrol($field, $device, $port)->status, 200, "portcontrol__${name}__is_accepted_from_an_admin";
}

done_testing;
