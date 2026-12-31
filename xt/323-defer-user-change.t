#!/usr/bin/env perl

# A deferred poll goes back in the queue and counts against the device. A
# deferred change that a user asked for ends in an error and is not counted.
#
# Only the schema is faked: the device_skip row and the admin row update.

use strict; use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Backend::Job;
use App::Netdisco::JobQueue::PostgreSQL ();

use Dancer qw/:moose :script !pass/;

config->{logger} = 'null';
config->{workers}->{BACKEND} = 'backend.example';

my ($deferrals, @searched, @updated);
{
  package FakeSchema;
  sub new       { return bless {}, $_[0] }
  sub resultset { return $_[0] }
  sub txn_do_locked  { return $_[2]->() }
  sub find_or_create { return $_[0] }
  sub increment_deferrals { $deferrals++ }
  sub search { push @searched, $_[1]; return $_[0] }
  sub update { push @updated, $_[1]; return 1 }
}
{
  no warnings 'redefine';
  *App::Netdisco::JobQueue::PostgreSQL::schema = sub { return FakeSchema->new };
}

sub defer {
  my $action = shift;
  ($deferrals, @searched, @updated) = (0);
  my $job = App::Netdisco::Backend::Job->new({
    job => 7, action => $action, device => '192.0.2.1', log => 'no connection',
  });
  return App::Netdisco::JobQueue::PostgreSQL::jq_defer($job);
}

foreach my $action (qw/contact location portcontrol portname power vlan/) {
  subtest "jqDefer__${action}__ends_in_an_error_and_is_not_counted" => sub {
    ok defer($action), 'the job row is written';
    is $deferrals, 0, 'the device gains no deferral';
    is_deeply \@searched, [{ job => 7 }], 'the row is this job';
    is $updated[0]->{status}, 'error', 'the job ends in an error';
    ok $updated[0]->{finished}, 'the job has a finish time';
    ok !exists $updated[0]->{backend}, 'the job stays with its backend';
    is $updated[0]->{log}, 'no connection', 'the log is kept';
  };
}

foreach my $action (qw/discover macsuck/) {
  subtest "jqDefer__${action}__is_queued_again_and_counted" => sub {
    ok defer($action), 'the job row is written';
    is $deferrals, 1, 'the device gains a deferral';
    is $updated[0]->{status}, 'queued', 'the job is queued again';
    ok exists $updated[0]->{backend} && !defined $updated[0]->{backend},
      'the job is free for any backend';
    ok !exists $updated[0]->{finished}, 'the job has no finish time';
  };
}

subtest 'jqDefer__deferrable_action__is_queued_again_and_not_counted' => sub {
  local config->{deferrable_actions} = ['macsuck'];
  ok defer('macsuck'), 'the job row is written';
  is $deferrals, 0, 'the device gains no deferral';
  is $updated[0]->{status}, 'queued', 'the job is queued again';
};

done_testing;
