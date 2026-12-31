#!/usr/bin/env perl

# A database error kept as a job's log names the statement, not its values.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::Worker 'strip_bind_values';
use Dancer qw/:moose :script !pass/;
use Dancer::Logger::Capture;

set logger => 'capture';
set log => 'debug';
my $trap = Dancer::Logger::Capture->trap;

{
  package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

my $statement = 'INSERT INTO device ( ip, name, snmp_comm) VALUES ( ?, ?, ? )';
my $prefix = 'DBI Exception: DBD::Pg::st execute failed: ERROR:  duplicate key'
  . qq{ [for Statement "$statement"};
my $where = " at lib/App/Netdisco/Example.pm line 12\n";

subtest 'strip_bind_values__dbi_message__keeps_error_and_statement' => sub {
  is strip_bind_values(
    "$prefix with ParamValues: 1='192.0.2.1', 2='b', 3='example-ro']$where"),
    "$prefix]";
  is strip_bind_values("$prefix]$where"), "$prefix]";
};

subtest 'strip_bind_values__value_with_bracket_and_newline__keeps_no_value' => sub {
  is strip_bind_values(
    "$prefix with ParamValues: 1='a] at b line 1\nexample-ro', 2='example-rw']$where"),
    "$prefix]";
  is strip_bind_values("$prefix with ParamValues: 1='example-ro'"), "$prefix]";
};

subtest 'strip_bind_values__row_in_the_detail__keeps_the_first_line_only' => sub {
  my $error = 'DBI Exception: DBD::Pg::st execute failed: ERROR:  null value in'
    . ' column "name" of relation "device" violates not-null constraint';
  my $tail = qq{ [for Statement "$statement" with ParamValues: 1='example-rw']$where};
  foreach my $detail ('DETAIL:  Failing row contains (192.0.2.1, null, example-ro).',
                      "DETAIL:  Fehlgeschlagene Zeile enth\x{e4}lt (null, example-ro).\nexample-ro).") {
    is strip_bind_values("$error\n$detail$tail"), qq{$error [for Statement "$statement"]};
  }
};

subtest 'strip_bind_values__value_holds_a_marker__shows_no_statement' => sub {
  my $error = 'DBI Exception: DBD::Pg::st execute failed: ERROR:  duplicate key';
  foreach my $value ('x [for Statement "example-ro', 'x with ParamValues: example-ro') {
    foreach my $text (
      qq{$error\nDETAIL:  Failing row contains ($value). [for Statement "$statement" with ParamValues: 1='a']$where},
      qq{$error [for Statement "$statement" with ParamValues: 1='$value', 2='example-rw']$where}) {
      my $got = strip_bind_values($text);
      unlike $got, qr/example-r[ow]/;
      like $got, qr/^\Q$error\E \[/;
    }
  }
};

subtest 'strip_bind_values__failed_insert_of_many_rows__keeps_the_first_line_only' => sub {
  my $error = q{DBIx::Class::Storage::DBI::_dbh_execute_for_fetch(): execute_for_fetch() aborted with}
    . q{ 'ERROR:  duplicate key value violates unique constraint "device_browser_pkey"};
  my $row = qq{{\n  ip => "192.0.2.1",\n  value => "example-ro",\n} at lib/App/Netdisco/Example.pm line 12\n};
  is strip_bind_values("$error' at populate slice:\n$row"), "$error' [row not shown]";
  is strip_bind_values("$error\nDETAIL:  Key (ip, oid)=(192.0.2.1, example-ro) already exists.' at populate slice:\n$row"),
    "$error [row not shown]";
};

subtest 'strip_bind_values__row_dump_for_one_column__is_not_shown' => sub {
  my $error = q{DBIx::Class::Storage::DBI::insert_bulk(): Inconsistent literal SQL value};
  is strip_bind_values("$error for column 'name' in populate slice:\n{\n  name => \"example-ro\",\n}\n"),
    "$error for column 'name' [row not shown]";
};

subtest 'strip_bind_values__statement_value_holds_the_row_marker__shows_no_values' => sub {
  my $statement = q{DBD::Pg::st execute failed: ERROR:  some error [for Statement "UPDATE device SET snmp_comm = ?, name = ? WHERE ip = ?"};
  my $text = qq{$statement with ParamValues: 1='example-ro', 2='sw1 at populate slice: x', 3='192.0.2.1'] at Example.pm line 3};
  my $shown = strip_bind_values($text);
  unlike $shown, qr/example-ro|ParamValues/, 'no value is shown';
  like $shown, qr/\Q$statement\E/, 'the statement stays';
};

subtest 'strip_bind_values__marker_repeated_many_times__takes_time_in_proportion' => sub {
  my $text = ('Failing row contains (' x 200_000) . '] x' . (' with ParamValues: ' x 200_000);
  my $before = (times)[0];
  strip_bind_values($text);
  strip_bind_values($text . qq{ [for Statement "$statement"]});
  cmp_ok((times)[0] - $before, '<', 2, 'CPU seconds spent');
};

subtest 'strip_bind_values__no_bind_values__returns_it_unchanged' => sub {
  my $text = "macsuck failed: no answer [192.0.2.1] at x line 1\n";
  is strip_bind_values($text), $text;
  is strip_bind_values(undef), undef;
  my $ref = { log => 'x' };
  is strip_bind_values($ref), $ref;
};

sub job_after_worker {
  my $worker = shift;
  my $job = App::Netdisco::Backend::Job->new({ job => 0, action => 'example' });
  my $runner = MyWorker->new();
  $runner->job($job);
  $runner->workers_main([$worker]);
  $trap->read;
  $runner->run_workers('workers_main');
  $job->finalise_status;
  return ($job, join "\n", map { $_->{message} } @{ $trap->read });
}

subtest 'run_workers__worker_dies_with_dbi_message__log_has_no_value' => sub {
  my ($job, $logged) = job_after_worker(sub {
    die "$prefix with ParamValues: 1='192.0.2.1', 2='b', 3='example-ro']$where";
  });
  is $job->status, 'error';
  like $job->log, qr/\Q$statement\E/;
  unlike $job->log, qr/example-ro/;
  like $logged, qr/\Q$statement\E/;
  unlike $logged, qr/example-ro/;
};

subtest 'try_connect__dies_with_dbi_message__log_has_no_value' => sub {
  no warnings qw/redefine once/;
  local *App::Netdisco::Transport::SNMP::load_cache_for_device = sub { {} };
  local *SNMP::Info::new = sub {
    die "$prefix with ParamValues: 1='192.0.2.1', 2='b', 3='example-rw']$where";
  };
  local config->{'snmp_try_slow_connect'} = 0;
  local config->{'device_auth'} = [{ tag => 'mine', driver => 'snmp', read => 1,
    write => 0, community => 'example-ro' }];
  $trap->read;
  my $died = !eval {
    App::Netdisco::Transport::SNMP::_snmp_connect_generic('read',
      App::Netdisco::DB->resultset('Device')->new_result({ ip => '192.0.2.1' }),
      'SNMP::Info');
    1;
  };
  my $logged = join "\n", $@, map { $_->{message} } @{ $trap->read };
  ok $died;
  like $logged, qr/caught error in try_connect: .*\Q$statement\E/;
  unlike $logged, qr/example-rw/;
};

subtest 'run_workers__statement_fails_in_dbix_class__log_has_no_value' => sub {
  plan skip_all => 'DBD::SQLite is not installed'
    unless eval { require DBD::SQLite; 1 };

  { package ExampleSchema::Result::Device;
    use base 'DBIx::Class::Core';
    __PACKAGE__->table('device');
    __PACKAGE__->add_columns(qw/ip name snmp_comm/);
    __PACKAGE__->set_primary_key('ip');
    package ExampleSchema;
    use base 'DBIx::Class::Schema';
    __PACKAGE__->register_class(Device => 'ExampleSchema::Result::Device');
  }
  my $schema = ExampleSchema->connect('dbi:SQLite::memory:');
  $schema->storage->dbh->do(
    'CREATE TABLE device (ip text PRIMARY KEY, name text, snmp_comm text)');
  my $devices = $schema->resultset('Device');
  $devices->create({ ip => '192.0.2.1', name => 'a', snmp_comm => 'x' });

  my ($job, $logged) = job_after_worker(sub {
    $devices->create({ ip => '192.0.2.1', name => 'b', snmp_comm => 'example-ro' });
  });
  is $job->status, 'error';
  like $job->log, qr/INSERT INTO device/;
  unlike $job->log, qr/example-ro/;
  unlike $logged, qr/example-ro/;
};

done_testing;
