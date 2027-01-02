#!/usr/bin/env perl

# The manager reads the titles of running pollers to see which jobs are
# already running. A title counts when it belongs to a process of the
# backend's own user and names the job's action and device in full, and a
# poller's title carries one marker, at its start.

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
config->{workers}->{min_runtime} = 0;

my (@queued, @locked, @running, @titles);

# The roles import these when they compile and namespace::clean then hides
# them, so they must be replaced before the roles are loaded.
BEGIN {
  no warnings 'redefine';
  *App::Netdisco::JobQueue::jq_getsome = sub { my @jobs = @queued; @queued = (); @jobs };
  *App::Netdisco::JobQueue::jq_lock = sub { push @locked, shift; 1 };
  *App::Netdisco::Util::MCE::prctl = sub {
    die "idle\n" if $_[0] =~ m/mgr: idle$/;
    push @titles, $_[0];
  };
}

require App::Netdisco::Backend::Role::Manager;
require App::Netdisco::Backend::Role::Poller;

{
  no warnings 'redefine';
  *Proc::ProcessTable::new = sub { bless {}, shift };
  *Proc::ProcessTable::table = sub {
    [ map { bless { %$_ }, 'FakeProcess' } @running ];
  };
}

{
  package FakeProcess;
  sub cmndline { $_[0]->{cmndline} }
  sub uid      { $_[0]->{uid} }

  package FakeQueue;
  sub new { my ($class, $job) = @_; return bless { job => $job }, $class }
  sub pending { 0 }
  sub enqueuep { }
  sub dequeue { return delete $_[0]->{job} }

  package FakeManager;
  sub wid { 1 }

  package FakePoller;
  sub new { my ($class, $job) = @_; return bless { queue => FakeQueue->new($job) }, $class }
  sub wid { 1 }
  sub run { }
  sub close_job { }
  sub exit { die "recycled\n" }
}

my $other_uid = $< + 1;

# runs one pass of the manager loop over one running process, and returns
# whether the queued job was booked out
sub booked {
  my ($queued_job, $title, $uid) = @_;
  @running = ({ cmndline => $title, uid => ($uid // $<) });
  @queued = (App::Netdisco::Backend::Job->new({
    job => 1, action => $queued_job->[0], device => $queued_job->[1] }));
  @locked = ();

  my $self = bless { queues => [{
    name => 'general', tasks => 1, actions => [], only => 0,
    queue => FakeQueue->new,
  }] }, 'FakeManager';
  my $stopped = try { App::Netdisco::Backend::Role::Manager::worker_body($self); q{} }
                catch { $_ };
  is $stopped, "idle\n", 'the manager loop completes';
  return scalar @locked;
}

# runs one pass of the poller's loop and returns the title the job ran under
sub title_of {
  my $job = App::Netdisco::Backend::Job->new({ job => 42, @_ });
  @titles = ();
  my $stopped = try { App::Netdisco::Backend::Role::Poller::worker_body(FakePoller->new($job)); q{} }
                catch { $_ };
  is $stopped, "recycled\n", 'the poller ran the job and recycled';
  return ($titles[-1], $job);
}

my @job = ('macsuck', '10.0.0.5');

subtest 'workerBody__the_same_job_running_as_the_backend_user__skips_it' => sub {
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.5 '), 0, 'without a port';
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.5'), 0, 'without the trailing space';
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.5 Gi1/0/1'), 0, 'with a port';
  is booked(\@job, 'perl: nd2: #2 poll: #7: macsuck 10.0.0.5  (perl)'), 0,
    'as BSD shows a title';
};

subtest 'workerBody__the_title_of_another_users_process__still_dispatches_it' => sub {
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.5 ', $other_uid), 1,
    'the job is booked out';
};

subtest 'workerBody__a_running_job_for_a_longer_address__still_dispatches_it' => sub {
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.50 '), 1,
    '10.0.0.50 is not mistaken for 10.0.0.5';
  is booked(\@job, 'nd2: #2 poll: #7: macsuck 10.0.0.5.example.net '), 1,
    'a longer name is not mistaken for 10.0.0.5';
};

subtest 'workerBody__a_marker_that_is_not_at_the_start_of_the_title__still_dispatches_it' => sub {
  is booked(\@job, 'nd2: #2 poll: #7: location 192.0.2.9 nd2: #1 poll: #1: macsuck 10.0.0.5'), 1,
    'the job is booked out';
  is booked(\@job, 'perl: nd2: #2 poll: #7: location 192.0.2.9 x: nd2: #1 poll: #1: macsuck 10.0.0.5 (perl)'), 1,
    'nor as BSD shows a title';
};

subtest 'workerBody__title_text__holds_no_control_characters' => sub {
  my ($title, $job) = title_of(
    action => 'location', device => '192.0.2.9', port => "Gi1/0/1\n\e[2Kmore\0text");
  unlike $title, qr/\p{Cc}/, 'the title has none';
  like $title, qr/^nd2: #1 poll: #42: location 192\.0\.2\.9 Gi1\/0\/1/, 'the rest of the title is as before';
  is $job->port, "Gi1/0/1\n\e[2Kmore\0text", 'the port of the job is as it was';
};

subtest 'workerBody__marker_text_in_the_port__is_not_a_marker_in_the_title' => sub {
  my ($title) = title_of(
    action => 'location', device => '192.0.2.9', port => 'nd2: #1 poll: #1: macsuck 10.0.0.5');
  is scalar(() = $title =~ m/nd2: #\d+ poll: #\d+:/g), 1, 'the title carries one marker';
  is booked(\@job, $title), 1, 'the manager still dispatches the job it names';

  ($title) = title_of(
    action => 'location', device => '192.0.2.9', port => 'nd2:: #1 poll: #1: macsuck 10.0.0.5');
  is scalar(() = $title =~ m/nd2: #\d+ poll: #\d+:/g), 1, 'also when its colon is doubled';
};

subtest 'workerBody__plain_job__titles_as_before' => sub {
  my ($title) = title_of(action => 'portcontrol', device => '192.0.2.1', port => 'Gi1/0/1');
  is $title, 'nd2: #1 poll: #42: portcontrol 192.0.2.1 Gi1/0/1', 'the title is unchanged';
  is booked(['portcontrol', '192.0.2.1'], $title), 0, 'the manager reads it as running';
};

done_testing;
