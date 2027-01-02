#!/usr/bin/env perl

# workers.tasks set to plain AUTO, with no arithmetic, started no workers at
# all. parse_max_workers scaled the CPU count only when an operator followed
# AUTO, and otherwise handed back the text 'AUTO', which the worker queues
# count as no workers, so the backend came up as a scheduler only node and no
# job ever ran. 'AUTO + 0' fell the same way, as its operand is false. Plain
# AUTO is the CPU count, as AUTO * 1 is, in workers.tasks and in a reserved
# queue's tasks alike.
#
# GET /api/v1/queue/status always said running: 0, as it counted jobs with the
# status 'running', which no job has. A job a backend has taken keeps the
# status 'queued' and gets that backend (jq_lock), and that is what /metrics
# counts as running. The database is faked with rows in memory; the route,
# its role check and its counting are the real ones.
#
# A backend that died and did not come back leaves its jobs in that state too,
# until they expire, and they all counted as running. The Job Queue page takes
# away those started longer ago than jobs_stale_after, and so does the route.

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

use Test::More 0.88;

use MCE::Util ();
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Util::MCE 'parse_max_workers';
use App::Netdisco::Backend::Queues qw/worker_queues total_workers/;
use Dancer ':tests';
use Dancer::Test;
use JSON::PP ();

config->{logger} = 'null';

my $ncpu = MCE::Util::get_ncpu();
plan skip_all => 'MCE::Util::get_ncpu found no CPUs' unless $ncpu;

subtest 'parse_max_workers__plain_auto__is_the_cpu_count' => sub {
  foreach my $tasks ('AUTO', 'auto', 'Auto', ' AUTO ', "AUTO\n", ' auto') {
    (my $name = $tasks) =~ s/\n/\\n/;
    is parse_max_workers($tasks), $ncpu, "'$name'";
  }
};

subtest 'parse_max_workers__auto_with_an_operand_of_zero__is_still_scaled' => sub {
  is parse_max_workers('AUTO + 0'), $ncpu, 'AUTO + 0';
  is parse_max_workers('AUTO - 0'), $ncpu, 'AUTO - 0';
  is parse_max_workers('AUTO * 0'), 0,     'AUTO * 0';
  is parse_max_workers('AUTO / 0'), 0,     'AUTO / 0';
};

subtest 'parse_max_workers__auto_with_each_operator_and_spacing__scales_the_cpu_count' => sub {
  foreach my $form ('AUTO*2', 'AUTO * 2', ' AUTO*2 ', 'auto  *  2') {
    is parse_max_workers($form), $ncpu * 2, "'$form'";
  }
  is parse_max_workers(' AUTO + 1 '), $ncpu + 1, "' AUTO + 1 '";
  is parse_max_workers('AUTO-1'),     $ncpu - 1, "'AUTO-1'";
  is parse_max_workers('AUTO/1'),     $ncpu,     "'AUTO/1'";
};

subtest 'parse_max_workers__not_auto__is_unchanged' => sub {
  is parse_max_workers(4),     4, 'a number';
  is parse_max_workers('4'),   4, 'a number as text';
  is parse_max_workers(' 4 '), 4, 'a number with spaces round it';
  is parse_max_workers(0),     0, 'zero';
  is parse_max_workers(undef), 0, 'undef';
  is parse_max_workers(''),    0, 'empty';

  # still not a count, so the worker queues treat them as no workers
  isnt parse_max_workers($_), $ncpu, "'$_' is not AUTO"
    for ('AUTOMATIC', 'auto2', 'AUTO *', 'AUTO x 2', 'many');
};

sub configure {
  my ($tasks, $queues) = @_;
  config->{workers}->{tasks}  = $tasks;
  config->{workers}->{queues} = $queues;
}

# netdisco-backend-fg starts and reports total_workers() workers, and runs as a
# scheduler only node when that is 0
subtest 'workerQueues__plain_auto__starts_a_worker_for_each_cpu' => sub {
  foreach my $tasks ('AUTO', 'auto', ' Auto ') {
    configure($tasks, {});
    is +(worker_queues())[0]->{tasks}, $ncpu, "general pool, tasks '$tasks'";
    is total_workers(), $ncpu, 'and the backend starts that many';
  }

  configure(2, { vlans => { tasks => 'AUTO', actions => ['vlan'] } });
  is total_workers(), 2 + $ncpu, 'a reserved queue with plain AUTO';

  configure(0, { vlans => { tasks => 'AUTO', actions => ['vlan'] } });
  is_deeply [ map { $_->{name} } worker_queues() ], [qw/general vlans/],
    'the reserved queue is not dropped as empty';
  is total_workers(), $ncpu, 'and a node of reserved queues only runs it';
};

subtest 'workerQueues__tasks_that_make_no_sense__are_still_no_workers' => sub {
  foreach my $tasks ('AUTO - 100000', 'AUTO * 0', 'AUTOMATIC', 'many', -1, undef) {
    configure($tasks, { vlans => { tasks => $tasks, actions => ['vlan'] } });
    is total_workers(), 0, defined $tasks ? "'$tasks'" : 'undef';
  }
};

# the admin table, as backends leave it: one job waiting, two taken by a
# backend, three left by one that died, and finished ones. started is how many
# seconds ago.
my @rows = (
  { status => 'queued', backend => undef },
  { status => 'queued', backend => 'nd-1', started => 5 },
  { status => 'queued', backend => 'nd-2', started => setting('jobs_stale_after') - 1 },
  { status => 'queued', backend => 'dead', started => setting('jobs_stale_after') },
  { status => 'queued', backend => 'dead', started => 86400 },
  { status => 'queued', backend => 'dead', started => 86400 * 13 },
  { status => 'done',   backend => 'nd-1' },
  { status => 'error',  backend => 'nd-1' },
  { status => 'info',   backend => 'nd-1' },
);

package FakeRS;
sub new { my ($class, $cond) = @_; return bless { cond => ($cond || {}) }, $class }
sub search { my ($self, $cond) = @_; return FakeRS->new({ %{ $self->{cond} }, %{ $cond || {} } }) }
sub count {
  my $self = shift;
  return scalar grep { my $row = $_; FakeRS::matches($row, $self->{cond}) } @rows;
}
sub matches {
  my ($row, $cond) = @_;
  foreach my $col (keys %$cond) {
    my $want = $cond->{$col};
    if (ref $want eq 'HASH' and exists $want->{'!='} and not defined $want->{'!='}) {
      return 0 unless defined $row->{$col};
    }
    elsif (not defined $want) { return 0 if defined $row->{$col} }
    elsif ($col eq 'started') {
      my ($sql, $seconds) = @{ $$want };
      die "cannot fake $sql" unless $sql eq '> (LOCALTIMESTAMP - ?::interval)';
      return 0 unless defined $row->{started} and $row->{started} < $seconds;
    }
    elsif (ref $want) { next } # the since filter, on finished
    else { return 0 unless defined $row->{$col} and $row->{$col} eq $want }
  }
  return 1;
}

package FakeSchema;
sub resultset { return FakeRS->new }

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

package main;

{
  no warnings 'redefine';
  *App::Netdisco::Web::API::Queue::schema = sub { bless {}, 'FakeSchema' };
  *App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
    return ($_[1] eq 'goodtoken' ? FakeUser->new('apiadmin') : undef);
  };
  *App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub {
    return FakeUser->new($_[1]);
  };
  *Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'apiadmin' } };
  *Dancer::Plugin::Auth::Extensible::user_roles = sub { return wantarray ? ('api_admin') : ['api_admin'] };
}

subtest 'queueStatus__jobs_a_backend_has_taken__are_counted_as_running' => sub {
  Dancer::Cookies->init;
  my $res = dancer_response(GET => '/api/v1/queue/status', { headers => [
    'Authorization' => 'goodtoken', 'Accept' => 'application/json' ] });
  is $res->status, 200, 'the request is answered';

  my $body = $res->content; $body = do { local $/; <$body> } if ref $body;
  my $status = JSON::PP::decode_json($body);

  is $status->{running}, 2, 'running counts the jobs booked to a backend, and no stale ones';
  is $status->{queued},  6, 'queued is unchanged, as /metrics counts it';
  is $status->{done},    1, 'done is unchanged';
  is $status->{failed},  1, 'failed is unchanged';
};

done_testing;
