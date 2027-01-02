#!/usr/bin/env perl

# #1851 A device that did not answer max_deferrals times is left alone for
# retry_after (ten times, seven days), and so is every job for it. A switch
# that was down for two days and came back was not polled for five more, though
# its neighbors reported it at each discover. Such a report now lets the jobs
# that wait for the device run again, until one fails to connect.
#
# Claims, kept apart:
#   - only a known device counts, and only when the neighbor table read just now
#     has it: not a neighbor stored on a port, nor one in a snapshot of a device;
#   - that is for each backend, and not until a fourteenth of retry_after (half
#     a day, by default) after the last failure, however many neighbors report
#     the device and how often. The report adds no job to the queue, and the
#     jobs of the device come after those of known and new devices;
#   - with one discover a day a device that never answers is tried each day, and
#     not every second day, as the try fails later in the day than the report;
#   - with retry_after at 0 there is no retry, nor in netdisco-do -R, where the
#     lock would be held until the discover ends.
#
# The first part fakes SNMP and the database. The second needs a database; the
# tables it writes are shadowed by temporary ones and rolled back.
#
# No DANCER_ENVDIR=/dev/null here: that empties the DSN.

use strict;
use warnings;

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::JobQueue qw/jq_retry jq_getsome jq_defer jq_complete/;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Plugin::Discover::Neighbors ();
use Dancer qw/:moose :script !pass/;
use Dancer::Plugin::DBIC 'schema';

set logger => 'null';
config->{$_} = true for qw/discover_neighbors queue_neighbors enable_incomplete_walk_protection/;
config->{$_} = [] for qw/skip_neighbors discover_no discover_only ignore_layers hooks/;
config->{deferrable_actions} = [];
config->{device_auth} = [{ driver => 'snmp' }];

{
  package FakeSNMP;
  our $AUTOLOAD;
  sub new { my ($class, %vals) = @_; return bless { %vals }, $class }
  sub walk_failures { [] }
  sub walk_status { $_[0]{walk_status}{$_[1]} }
  sub AUTOLOAD {
    my $self = shift;
    (my $method = $AUTOLOAD) =~ s/.*:://;
    return if $method eq 'DESTROY' or not exists $self->{$method};
    return $self->{$method};
  }

  package FakePort;
  sub new { my ($class, %cols) = @_; return bless { %cols }, $class }
  sub AUTOLOAD {
    our $AUTOLOAD;
    (my $column = $AUTOLOAD) =~ s/.*:://;
    return $_[0]{$column};
  }
  sub store_column { $_[0]{$_[1]} = $_[2] }
  sub update { my ($self, $set) = @_; $self->{$_} = $set->{$_} for keys %$set; return $self }
  sub discard_changes { $_[0] }

  package FakeRS;
  sub new { my ($class, @rows) = @_; return bless { rows => [@rows] }, $class }
  sub all { @{ $_[0]{rows} } }
  sub search { $_[0] } sub reset { $_[0] } sub get_column { $_[0] }
  sub next { return } sub delete { 0 } sub update { 0 } sub as_query { \['(SELECT 1)'] }
  sub resultset { $_[0] }
  sub txn_do { $_[1]->() }

  package FakeDevice;
  sub new { my ($class, %cols) = @_; return bless { %cols }, $class }
  sub ip { $_[0]{ip} }
  sub in_storage { $_[0]{known} }
}

# the addresses that 192.0.2.1 asks to have tried again, and those it queues.
# 192.0.2.x is known, and has 203.0.113.x as well; 198.51.100.x is new
sub after_discover {
  my (%snmp) = @_;
  my $manual = delete $snmp{manual};
  my (@retried, @queued);
  delete @{ vars() }{qw/device_ports queued neighbor_queue/};

  my $device = App::Netdisco::DB->resultset('Device')->new_result({ ip => '192.0.2.1' });
  $device->in_storage(1);
  # every port has a neighbor stored from an earlier discover
  my $ports = FakeRS->new(map { FakePort->new(port => "Gi1/$_", remote_ip => "192.0.2.5$_",
    is_uplink => 1, manual_topo => ($manual ? 1 : 0)) } 1 .. 4);
  my $snmp = FakeSNMP->new(has_topo => 1, interfaces => { map {($_ => "Gi1/$_")} 1 .. 4 },
    c_if => { map {( "$_.1" => $_ )} 1 .. 4 }, c_port => {}, c_platform => {}, c_cap => {},
    c_id => {}, c_ip => {}, %snmp);

  my $pkg = 'App::Netdisco::Worker::Plugin::Discover::Neighbors';
  no strict 'refs';
  no warnings qw/redefine once/;
  local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
  local *App::Netdisco::DB::Result::Device::ports = sub { $ports };
  local *{"${pkg}::schema"} = sub { FakeRS->new };
  local *{"${pkg}::warning"} = sub { 1 };
  # queue_neighbors off sets discover_only, which the real one obeys
  local config->{'discover_only'} = config->{'discover_only'};
  local *{"${pkg}::is_discoverable"} = sub { not ref '' eq ref config->{'discover_only'} };
  local *{"${pkg}::queue_neighbor"} = sub { push @queued, $_[1]; 1 };
  local *{"${pkg}::jq_retry"} = sub { push @retried, @_; @_ };
  local *{"${pkg}::get_device"} = sub {
    (my $ip = shift) =~ s/^203\.0\.113\./192.0.2./;
    return FakeDevice->new(ip => $ip, known => scalar($ip =~ m/^192\.0\.2\./));
  };

  my ($worker) = map { @$_ } values %{ vars->{workers}{discover}{main}{neighbors} };
  my $status = $worker->(App::Netdisco::Backend::Job->new({
    job => 0, device => $device, action => 'discover::neighbors' }));
  return { retried => [sort @retried], queued => [sort @queued], status => $status->status };
}

is_deeply after_discover(c_ip => { '1.1' => '192.0.2.10', '2.1' => '198.51.100.20' }),
  { retried => ['192.0.2.10'], queued => ['198.51.100.20'], status => 'info' },
  'neighbors__known_and_new__only_the_known_one_is_retried';
is_deeply after_discover(c_ip => { '1.1' => '203.0.113.10' })->{retried}, ['192.0.2.10'],
  'neighbors__known_by_another_address__retried_by_its_own';
is_deeply after_discover(c_ip => { '1.1' => '192.0.2.10', '2.1' => '192.0.2.10' })->{retried},
  ['192.0.2.10'], 'neighbors__on_two_ports__retried_once';
is_deeply after_discover(c_id => { '1.1' => 'Switch', '2.1' => 'Switch', '3.1' => 'Switch' },
    c_ip => { '1.1' => '192.0.2.10', '2.1' => '192.0.2.11', '3.1' => '198.51.100.20' }),
  { retried => ['192.0.2.10', '192.0.2.11'], queued => [], status => 'info' },
  'neighbors__same_id__each_known_one_is_retried_and_the_new_one_still_skipped';

is_deeply after_discover()->{retried}, [],
  'neighbors__only_stored_on_the_ports__not_retried';
is_deeply after_discover(has_topo => undef)->{retried}, [],
  'neighbors__protocols_off__not_retried';
{
  my %short = (walk_status => { c_ip => { method => 'c_ip', leaf => 'X::c_ip', reason => 'timeout',
    rows => 1, walk => 'bulkwalk', complete => 0 } });
  is_deeply after_discover(%short, c_ip => { '1.1' => '192.0.2.10' })->{retried}, ['192.0.2.10'],
    'neighbors__short_walk__only_the_one_it_read_is_retried';
  is_deeply after_discover(%short)->{retried}, [],
    'neighbors__short_walk_read_nothing__stored_ones_not_retried';
}
is_deeply after_discover(offline => 1, c_ip => { '1.1' => '192.0.2.10' })->{retried}, [],
  'neighbors__snapshot_of_a_device__not_retried';
is_deeply after_discover(manual => 1, c_ip => { '1.1' => '192.0.2.10' })->{retried}, [],
  'neighbors__on_a_port_with_a_manual_link__not_retried';
{
  local config->{'queue_neighbors'} = false;
  is_deeply after_discover(c_ip => { '1.1' => '192.0.2.10' })->{retried}, [],
    'neighbors__queue_neighbors_off__not_retried';
}
{
  local $ENV{ND2_DB_ROLLBACK} = 1;
  is_deeply after_discover(c_ip => { '1.1' => '192.0.2.10' })->{retried}, [],
    'neighbors__netdisco_do_with_rollback__not_retried';
}

# --- with a database

var(tenant => 'netdisco'); # one connection for all, to see the temporary tables
my $schema = eval {
  my $s = schema('netdisco');
  $s->storage->dbh_do(sub { $_[1]->do('SELECT 1 FROM device_skip LIMIT 1') });
  $s;
};
my $why = $@;

SKIP: {
  skip "no usable netdisco database: $why", 15 if not $schema;

  my $dbh = $schema->storage->dbh;
  my $workers = setting('workers');
  @$workers{qw/BACKEND max_deferrals retry_after/} = ('xt-a', 10, '7 days');

  $schema->txn_begin;
  $dbh->do('SET LOCAL client_min_messages = warning');
  $dbh->do("CREATE TEMP TABLE $_ (LIKE $_ INCLUDING ALL)") for qw/admin device device_skip/;

  my $start = sub {
    $dbh->do("DELETE FROM pg_temp.$_") for qw/admin device device_skip/;
    $dbh->do(q{INSERT INTO pg_temp.device (ip, layers) VALUES (?, '00000110')}, undef, $_)
      for map { "192.0.2.$_" } 10 .. 12;
  };
  my $skip = sub {
    my ($ip, $deferrals, $ago, $backend) = @_;
    $dbh->do('INSERT INTO pg_temp.device_skip (backend, device, deferrals, last_defer)'
      .' VALUES (?, ?, ?, LOCALTIMESTAMP - ?::interval)', undef, $backend || 'xt-a', $ip, $deferrals, $ago);
  };
  my $queue = sub {
    $dbh->do(q{INSERT INTO pg_temp.admin (action, device, status) VALUES ('discover', ?, 'queued')},
      undef, $_) for @_;
  };
  my $deferrals = sub {
    return $dbh->selectcol_arrayref('SELECT deferrals FROM pg_temp.device_skip ORDER BY device, backend');
  };

  $start->();
  $skip->('192.0.2.10', 12, '2 days');
  $skip->('192.0.2.11', 10, '2 days');
  $queue->('192.0.2.10', '192.0.2.11');
  is scalar(jq_getsome(5)), 0, 'retry__not_reported__no_job_is_taken';
  is_deeply [jq_retry('192.0.2.10', '192.0.2.12')], ['192.0.2.10'],
    'retry__reported_after_two_days__only_the_one_that_had_stopped';
  is_deeply [map { $_->device } jq_getsome(5)], ['192.0.2.10'],
    'retry__reported_after_two_days__only_its_job_is_taken';
  is_deeply $dbh->selectcol_arrayref(q{SELECT LOCALTIMESTAMP - last_defer = '2 days' FROM pg_temp.device_skip}),
    [1, 1], 'retry__last_failure__stays_as_it_was';

  $start->();
  $skip->('192.0.2.10', 10, '11 hours');
  $skip->('192.0.2.11', 9, '2 days');
  is_deeply [jq_retry('192.0.2.10', '192.0.2.11')], [], 'retry__tried_today_or_not_given_up__nothing_to_do';

  $start->();
  $skip->('192.0.2.10', 10, '2 days', $_) for qw/xt-a xt-b/;
  is_deeply [[jq_retry('192.0.2.10')], $deferrals->()], [['192.0.2.10'], [9, 9]],
    'retry__two_backends__one_round_each';

  $start->();
  $skip->('192.0.2.10', 10, '2 days');
  $dbh->do(q{INSERT INTO pg_temp.admin (action, device, status) VALUES (?, '192.0.2.10', 'queued')},
    undef, $_) for qw/discover macsuck arpnip/;
  jq_retry('192.0.2.10');
  my @round = jq_getsome(5);
  jq_defer($_) for @round;
  is_deeply [(join ' ', sort map { $_->action } @round), scalar(jq_getsome(5)), jq_retry('192.0.2.10')],
    ['arpnip discover macsuck', 0], 'retry__three_jobs_taken_together__each_runs_once';

  {
    no warnings 'redefine';
    local *DBIx::Class::ResultSet::update = sub { die "no update\n" };
    $start->();
    $skip->('192.0.2.10', 10, '2 days');
    is_deeply [[jq_retry('192.0.2.10')], $deferrals->()], [[], [10]],
      'retry__the_update_fails__none_is_returned';
  }
  {
    local $workers->{retry_after} = '100 years'; # as Configuration.pm reads 0
    $start->();
    $skip->('192.0.2.10', 10, '300 days');
    is_deeply [jq_retry('192.0.2.10')], [], 'retry__retry_after_is_0__never';
  }

  # four weeks of a device that never answers. the clock stands still in a
  # transaction, so each hour makes the last failure an hour older
  my $tries_in_four_weeks = sub {
    my ($reports_an_hour, $once_a_day) = @_;
    my $tries = 0;
    $start->();
    $skip->('192.0.2.10', 10, '0 hours');
    $queue->('192.0.2.10');
    foreach my $hour (1 .. 28 * 24) {
      $dbh->do(q{UPDATE pg_temp.device_skip SET last_defer = last_defer - '1 hour'::interval});
      jq_retry('192.0.2.10') for 1 .. ($once_a_day ? ($hour % 24 == 7) : $reports_an_hour);
      # with one report a day, the busy queue gets to the try two hours later
      next if $once_a_day and $hour % 24 != 9;
      while (my ($job) = jq_getsome(1)) { $tries++; jq_defer($job) }
    }
    return [$tries, $dbh->selectrow_array('SELECT count(*) FROM pg_temp.admin')];
  };
  is_deeply $tries_in_four_weeks->(0), [4, 1], 'retry__four_weeks_not_reported__a_try_each_week';
  is_deeply $tries_in_four_weeks->(5), [56, 1],
    'retry__four_weeks_reported_five_times_an_hour__two_tries_a_day_and_no_new_job';
  is_deeply $tries_in_four_weeks->(1, 'once a day'), [27, 1],
    'retry__four_weeks_reported_once_a_day__a_try_each_day';

  $start->();
  $skip->('192.0.2.10', 10, '2 days');
  $queue->('192.0.2.10', '198.51.100.20', '192.0.2.11');
  jq_retry('192.0.2.10');
  is_deeply [map { $_->device } jq_getsome(5)], ['192.0.2.11', '198.51.100.20', '192.0.2.10'],
    'retry__other_jobs_waiting__comes_after_known_and_new_devices';

  my ($job) = grep { $_->device eq '192.0.2.10' } jq_getsome(5);
  $job->status('done');
  jq_complete($job);
  is_deeply $deferrals->(), [0], 'retry__it_answers__the_failures_are_forgotten';

  # without a job of its own, the next discoverall has to take it
  my $due = sub {
    return $schema->resultset('Virtual::WalkJobs')->search(undef, { bind => [
      'discover', 'discover', @$workers{qw/max_deferrals retry_after/}, 'discover', '0 seconds',
    ]})->get_column('ip')->all;
  };
  $start->();
  $skip->('192.0.2.10', 10, '2 days');
  my $before = join ' ', $due->();
  jq_retry('192.0.2.10');
  is_deeply [$before, join ' ', $due->()],
    ['192.0.2.11 192.0.2.12', '192.0.2.10 192.0.2.11 192.0.2.12'],
    'retry__no_job_waiting__is_in_the_next_discoverall';

  $schema->txn_rollback;
}

done_testing;
