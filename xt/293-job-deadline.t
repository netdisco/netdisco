#!/usr/bin/env perl

# A job that reaches its time limit starts no further workers.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Backend::Job;
use aliased 'App::Netdisco::Worker::Status';
use Dancer qw/:moose :script !pass/;
use Try::Tiny;

our @ran;
{ package TestRunner;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}
{
  no warnings qw/redefine once/;
  *TestRunner::load_workers = sub { };
  *App::Netdisco::Backend::Job::apply_config_overrides = sub { };
}

sub run_with {
  my (%workers) = @_;
  @ran = ();
  my $runner = TestRunner->new;
  my $job = App::Netdisco::Backend::Job->new({ job => 0, action => 'xt', device => undef });
  $runner->workers_check([ sub { push @ran, 'check'; Status->done('ok') } ]);
  $runner->workers_main($workers{main});
  $runner->workers_late([ sub { push @ran, 'late'; Status->done('ok') } ]);
  local $SIG{ALRM} = sub { die "the test itself took too long\n" };
  $runner->run($job);
  return $job;
}

config->{'job_targets_prefix'} = ['xt'];
config->{'xt_timeout'} = 1;

my $stall = sub { push @ran, 'stall'; my $end = time + 3; select(undef, undef, undef, 0.2) while time < $end; Status->done('ok') };
my $quick = sub { push @ran, 'quick'; Status->done('ok') };

my $job = run_with(main => [$stall, $stall, $quick]);
is_deeply \@ran, ['check', 'stall'], 'run__worker_stalls_past_the_timeout__starts_no_other';
is $job->status, 'error', 'run__worker_stalls_past_the_timeout__is_an_error';
like $job->log, qr/timed out after 1 sec/, 'run__worker_stalls_past_the_timeout__says_so';

# as the SSH workers do around a session
my $wait = sub { my $end = time + 3; select(undef, undef, undef, 0.2) while time < $end };
my $catcher = sub { push @ran, 'catcher'; my $how = try { $wait->(); 'whole' } catch { 'cut' }; Status->defer($how) };
my $rethrower = sub { push @ran, 'rethrower'; try { $wait->() } catch { die "session failed: $_\n" }; Status->done('ok') };

$job = run_with(main => [$catcher, $stall, $quick]);
is_deeply \@ran, ['check', 'catcher'], 'run__worker_catches_the_timeout__starts_no_other';
is $job->status, 'error', 'run__worker_catches_the_timeout__is_an_error';
like $job->log, qr/timed out after 1 sec/, 'run__worker_catches_the_timeout__says_so';

$job = run_with(main => [$rethrower, $stall, $quick]);
is_deeply \@ran, ['check', 'rethrower'], 'run__worker_dies_with_the_timeout_as_text__starts_no_other';
is $job->status, 'error', 'run__worker_dies_with_the_timeout_as_text__is_an_error';
like $job->log, qr/timed out after 1 sec/, 'run__worker_dies_with_the_timeout_as_text__says_so';

$job = run_with(main => [$quick, $quick]);
is_deeply \@ran, [qw/check quick quick late/], 'run__within_the_timeout__runs_every_worker';
is $job->status, 'done', 'run__within_the_timeout__is_done';

done_testing;
