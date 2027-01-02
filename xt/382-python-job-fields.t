#!/usr/bin/env perl

# A job that the backend takes up again after a restart is built from its whole
# row, so it has a backend, which a new job does not. Every field that is set
# goes to Python, and JobManager refuses one it does not know, so each worklet
# of such a job failed.

use strict;
use warnings;

use Test::More 0.88;
use File::Slurper 'read_text';
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;

my $source = read_text('share/python/netdisco/netdisco/util/job.py');
my ($class) = $source =~ m/^class JobManager:\n(.+?)^\s+def /ms;
my %known = map { $_ => 1 } ($class =~ m/^    (\w+):/mg);

subtest 'job_manager__job_taken_up_after_restart__knows_every_field' => sub {
  ok($known{action}, 'the fields of JobManager were read');

  my %row = map { $_ => 'x' } App::Netdisco::DB->source('Admin')->columns;
  my $job = App::Netdisco::Backend::Job->new({ %row });

  is($job->backend, 'x', 'the job has a backend');
  is_deeply([ grep { not $known{$_} } sort keys %$job ], [], 'JobManager knows every field');
};

subtest 'job_manager__any_job__knows_every_attribute' => sub {
  my @attributes = qw/only_namespace job_priority is_cancelled is_offline _current_phase _statuslist/;
  is_deeply([ grep { not $known{$_} } @attributes ], [], 'also those that are not in the row');
};

done_testing;
