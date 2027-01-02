#!/usr/bin/env perl

# The job action and the device are matched as text, and the device as a whole.
# Without the end of the device, a job for 10.1.1.2 was taken for a duplicate
# while the same action ran on 10.1.1.25 or 10.1.1.253, and waited for it.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Backend::Job;
use App::Netdisco::JobQueue ();
use App::Netdisco::Util::MCE ();
use Proc::ProcessTable;

use Try::Tiny;

use Dancer qw/:moose :script !pass/;

config->{logger} = 'null';

my (@queued, @locked, @running);

# Manager.pm imports these when it compiles and namespace::clean then hides
# them, so they must be replaced before it is loaded.
BEGIN {
  no warnings 'redefine';
  *App::Netdisco::JobQueue::jq_getsome = sub { my @jobs = @queued; @queued = (); @jobs };
  *App::Netdisco::JobQueue::jq_lock = sub { push @locked, shift; 1 };
  *App::Netdisco::Util::MCE::prctl = sub { die "idle\n" if $_[0] =~ m/mgr: idle$/ };
}

require App::Netdisco::Backend::Role::Manager;

{
  no warnings 'redefine';
  *Proc::ProcessTable::new = sub { bless {}, shift };
  *Proc::ProcessTable::table = sub {
    [ map { bless { cmndline => $_, uid => $< }, 'FakeProcess' } @running ];
  };
}

{
  package FakeProcess;
  sub cmndline { $_[0]->{cmndline} }

  package FakeQueue;
  sub pending { 0 }
  sub enqueuep { }

  package FakeManager;
  sub wid { 1 }
}

sub job {
  my ($action, $device, $port) = @_;
  return App::Netdisco::Backend::Job->new({
    job => 1, action => $action, device => $device, port => $port });
}

# runs one pass of the manager loop, returning how it stopped and
# whether the queued job was booked out
sub manage {
  my ($queued_job, $running_job) = @_;
  @running = (sprintf 'nd2: #2 poll: #7: %s', job(@$running_job)->display_name);
  @queued = (job(@$queued_job));
  @locked = ();

  my $self = bless { queues => [{
    name => 'general', tasks => 1, actions => [], only => 0,
    queue => bless({}, 'FakeQueue'),
  }] }, 'FakeManager';
  my $stopped = '';
  try { App::Netdisco::Backend::Role::Manager::worker_body($self) }
  catch { $stopped = $_ };
  return ($stopped, scalar @locked);
}

subtest 'workerBody__an_action_that_is_not_a_valid_pattern__still_dispatches_it' => sub {
  my ($stopped, $dispatched) = manage(['cf_(', '10.1.1.1'], ['discover', '10.1.1.1']);
  is $stopped, "idle\n", 'the manager loop completes';
  is $dispatched, 1, 'the job is booked out';
};

subtest 'workerBody__an_action_resembling_a_running_one__still_dispatches_it' => sub {
  my ($stopped, $dispatched) = manage(['disc.ver', '10.1.1.1'], ['discover', '10.1.1.1']);
  is $stopped, "idle\n", 'the manager loop completes';
  is $dispatched, 1, 'disc.ver is not mistaken for discover';
};

subtest 'workerBody__the_same_job_already_running__skips_it' => sub {
  my ($stopped, $dispatched) = manage(['discover', '10.1.1.1'], ['discover', '10.1.1.1']);
  is $stopped, "idle\n", 'the manager loop completes';
  is $dispatched, 0, 'the duplicate is not booked out';
};

subtest 'workerBody__the_same_job_running_on_a_port__skips_it' => sub {
  my ($stopped, $dispatched) = manage(['discover', '10.1.1.1'], ['discover', '10.1.1.1', 'Gi1/0/1']);
  is $stopped, "idle\n", 'the manager loop completes';
  is $dispatched, 0, 'the duplicate is not booked out';
};

subtest 'workerBody__a_device_that_begins_a_running_one__still_dispatches_it' => sub {
  foreach my $pair (['10.1.1.2', '10.1.1.253'], ['10.1.1.2', '10.1.1.25'],
                    ['2001:db8::1', '2001:db8::12']) {
    my ($stopped, $dispatched) = manage(['macsuck', $pair->[0]], ['macsuck', $pair->[1]]);
    is $stopped, "idle\n", 'the manager loop completes';
    is $dispatched, 1, "$pair->[0] is not mistaken for $pair->[1]";
  }
};

subtest 'workerBody__a_device_matching_a_running_one_as_a_pattern__still_dispatches_it' => sub {
  my ($stopped, $dispatched) = manage(['discover', '10.1.1.1'], ['discover', '10.111.1.5']);
  is $stopped, "idle\n", 'the manager loop completes';
  is $dispatched, 1, '10.1.1.1 is not mistaken for 10.111.1.5';
};

done_testing;
