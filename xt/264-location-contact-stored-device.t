#!/usr/bin/env perl

# The location and contact workers run only for a device already in the inventory,
# as the port control workers do, and only for a user the web route would
# accept: an admin, or a port_control user whose role covers the device when no
# access rule reads the field. netdisco-do --force skips the user checks.
#
# The real runner and workers run here. Only the SNMP connection, the ACL
# Manager read, the user lookup and the device row update are replaced.

use strict; use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; delete $ENV{ND2_DO_FORCE} }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::ManagedConfig ();
use App::Netdisco::Util::Port ();

use Dancer qw/:moose :script !pass/;

config->{logger} = 'null';
config->{enable_python_worklets} = 0;
config->{device_auth} = [ { driver => 'snmp' } ];

{
  package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

{
  package FakeUser;
  sub new { my ($c, %a) = @_; return bless { port_control => 1, admin => 0, portctl_roles => [], %a }, $c }
  sub port_control  { $_[0]->{port_control} }
  sub admin         { $_[0]->{admin} }
  sub portctl_roles { $_[0]->{portctl_roles} }
}

{
  package FakeSNMP;
  sub new { return bless {}, $_[0] }
  sub set_location { $_[0]->{location} = $_[1]; return 1 }
  sub set_contact  { $_[0]->{contact}  = $_[1]; return 1 }
  sub location { return $_[0]->{location} }
  sub contact  { return $_[0]->{contact} }
  sub clear_cache { return }
}

{
  package FakeUsers;
  sub new       { return bless {}, $_[0] }
  sub resultset { return $_[0] }
  sub find      { return ($_[1]->{username} eq 'root' ? FakeUser->new(admin => 1) : undef) }
}

my (@connected, @updated);
{
  no warnings qw/redefine once/;
  *App::Netdisco::Util::Port::schema = sub { return FakeUsers->new };
  *App::Netdisco::Transport::SNMP::writer_for
    = sub { push @connected, $_[1]->ip; return FakeSNMP->new };
  *App::Netdisco::Util::ManagedConfig::_refresh = sub { return };
  *App::Netdisco::DB::Result::Device::update
    = sub { push @updated, $_[1]; return $_[0] };
}

sub run_job {
  my ($action, $in_storage, $user) = @_;
  @connected = @updated = ();

  my $device = App::Netdisco::DB->resultset('Device')
    ->new_result({ ip => '192.0.2.1' });
  $device->in_storage($in_storage);

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, action => $action, device => $device, subaction => 'new value',
    username => $user,
  });
  MyWorker->new->run($job);
  return $job;
}

foreach my $action (qw/location contact/) {
  subtest "${action}__device_not_in_the_inventory__is_refused_without_connecting" => sub {
    my $job = run_job($action, 0, FakeUser->new);
    is $job->status, 'error', 'the job fails';
    like $job->log, qr/192\.0\.2\.1 not yet discovered/, 'the log says why';
    is_deeply \@connected, [], 'no SNMP connection is opened';
    is_deeply \@updated, [], 'nothing is stored';
  };

  subtest "${action}__device_in_the_inventory__is_updated" => sub {
    my $job = run_job($action, 1, FakeUser->new);
    is $job->status, 'done', 'the job succeeds';
    is_deeply \@connected, ['192.0.2.1'], 'the device is contacted once';
    is_deeply \@updated, [{ $action => 'new value' }], 'the new value is stored';
  };

  my $refused = sub {
    my ($user, $what) = @_;
    my $job = run_job($action, 1, $user);
    is $job->status, 'error', "$what: the job fails";
    like $job->log, qr/^Permission denied to change $action/, "$what: the log says why";
    is_deeply \@connected, [], "$what: no SNMP connection is opened";
    is_deeply \@updated, [], "$what: nothing is stored";
  };
  my $allowed = sub {
    my ($user, $what) = @_;
    is run_job($action, 1, $user)->status, 'done', "$what: the job succeeds";
    is_deeply \@updated, [{ $action => 'new value' }], "$what: the new value is stored";
  };

  subtest "${action}__job_without_a_permitted_user__is_refused_without_connecting" => sub {
    $refused->(undef, 'no username');
    $refused->(FakeUser->new(port_control => 0), 'a user without port_control');
    $allowed->(FakeUser->new(port_control => 0, admin => 1), 'an admin');
    $refused->('nobody', 'a username that is not a user');
    $allowed->('root', 'the username of an admin');
    local $ENV{ND2_DO_FORCE} = 1;
    $allowed->(undef, 'no username, with --force');
    $allowed->('nobody', 'a username that is not a user, with --force');
  };

  subtest "${action}__user_with_a_port_control_role__is_held_to_its_devices" => sub {
    # each job puts back the roles it began with, so change those
    local $App::Netdisco::Util::ManagedConfig::YAML{portctl_by_role}
      = { here => ['192.0.2.1'], there => { '192.0.2.99' => 'port:.*' } };
    $allowed->(FakeUser->new(portctl_roles => ['here']), 'a role with the device');
    $refused->(FakeUser->new(portctl_roles => ['there']), 'a role without the device');
    $refused->(FakeUser->new(portctl_roles => ['nosuchrole']), 'a role not configured');
    $allowed->(FakeUser->new(admin => 1, portctl_roles => ['there']), 'an admin');
  };

  subtest "${action}__field_read_by_an_access_rule__is_for_admins" => sub {
    local config->{skip_neighbors} = ["$action:lab.*"];
    $refused->(FakeUser->new, 'a port_control user');
    $allowed->(FakeUser->new(admin => 1), 'an admin');
    local $ENV{ND2_DO_FORCE} = 1;
    $allowed->(FakeUser->new, 'a port_control user, with --force');
  };
}

done_testing;
