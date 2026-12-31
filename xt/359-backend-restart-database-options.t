#!/usr/bin/env perl

# The backend starts itself again for workers.memory_limit. The first start
# exports the database host without its options (for psql), and the second
# start must not build its connection from that.

use strict;
use warnings;

use Test::More 0.88;
use File::Temp 'tempdir';
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

my $dir = tempdir(CLEANUP => 1);

# The programs below use the copy of share/ made here. One of their own would stay
# behind, as exec skips the cleanup.
my ($share) = grep { not ref $_ and -d "$_/auto/share/dist/App-Netdisco" } @INC;
$ENV{PERL5LIB} = join ':', $share, grep { defined and length } $ENV{PERL5LIB};
my $options = 'sslmode=verify-full;sslrootcert=/etc/ssl/ca.pem';

open my $program, '>', "$dir/start.pl" or die $!;
print $program <<'ENDPERL';
use strict; use warnings;
BEGIN { require DBI; no warnings 'redefine'; *DBI::connect = sub { die "no database in this test\n" } }
use App::Netdisco;
use Dancer ':script';
use App::Netdisco::Backend::MemoryLimit 'limit_memory';
config->{logger} = 'null';
my $again = $ENV{NETDISCO_MEMORY_LIMIT};
limit_memory($^X, '-Ilib', $0);
print +($again ? 'second' : 'first'), ' ', setting('plugins')->{DBIC}->{default}->{dsn},
  ' PGHOST=', $ENV{PGHOST},
  (map { " NETDISCO_DOMAIN=$_" } grep { defined }
    { App::Netdisco::Configuration::database_env_at_start() }->{NETDISCO_DOMAIN}), "\n";
ENDPERL
close $program;

sub dsn_after_restart {
  my ($host_in_file, %env) = @_;
  open my $config, '>', "$dir/deployment.yml" or die $!;
  print $config "database:\n  name: 'netdisco'\n  user: 'u'\n  pass: 'p'\n  host: '$host_in_file'\n",
    "workers:\n  memory_limit: 2048\n";
  close $config;

  local %ENV = (%ENV, DANCER_ENVDIR => $dir, DANCER_ENVIRONMENT => 'deployment', %env);
  delete @ENV{ grep { not exists $env{$_} }
    qw/NETDISCO_MEMORY_LIMIT NETDISCO_DB_HOST_WITH_OPTIONS NETDISCO_DB_HOST PGHOST NETDISCO_DB_PORT PGPORT NETDISCO_DB_NAME
       NETDISCO_DBNAME PGDATABASE NETDISCO_DB_USER PGUSER NETDISCO_DB_PASS PGPASSWORD NETDISCO_DB_TENANT
       NETDISCO_DOMAIN/ };
  return scalar `$^X -Ilib $dir/start.pl 2>&1`;
}

is dsn_after_restart("db.example.com;$options"),
  "second dbi:Pg:dbname=netdisco;host=db.example.com;$options PGHOST=db.example.com\n",
  'backend_restart__options_in_database_host__are_in_the_dsn_of_the_second_start';

is dsn_after_restart('other.example.com', NETDISCO_DB_HOST => "db.example.com;$options"),
  "second dbi:Pg:dbname=netdisco;host=db.example.com;$options PGHOST=db.example.com\n",
  'backend_restart__options_in_NETDISCO_DB_HOST__are_in_the_dsn_of_the_second_start';

is dsn_after_restart('db.example.com', PGPORT => 5433),
  "second dbi:Pg:dbname=netdisco;host=db.example.com;port=5433 PGHOST=db.example.com\n",
  'backend_restart__port_from_the_environment__is_added_once';

is dsn_after_restart('db.example.com'),
  "second dbi:Pg:dbname=netdisco;host=db.example.com PGHOST=db.example.com\n",
  'backend_restart__plain_host__is_unchanged';

# A Netdisco program that another one starts, such as netdisco-do from an exec
# hook, inherits the host as exported, without its options.
open my $child_program, '>', "$dir/child.pl" or die $!;
print $child_program <<'ENDPERL';
use strict; use warnings;
BEGIN { require DBI; no warnings 'redefine'; *DBI::connect = sub { die "no database in this test\n" } }
use App::Netdisco;
use Dancer ':script';
config->{logger} = 'null';
if (not $ENV{ND_TEST_IS_CHILD}) { $ENV{ND_TEST_IS_CHILD} = 1; exec $^X, '-Ilib', $0 }
print 'child ', setting('plugins')->{DBIC}->{default}->{dsn}, ' PGHOST=', $ENV{PGHOST}, "\n";
ENDPERL
close $child_program;

sub dsn_of_child {
  my ($host_in_file, %env) = @_;
  open my $config, '>', "$dir/deployment.yml" or die $!;
  print $config "database:\n  name: 'netdisco'\n  user: 'u'\n  pass: 'p'\n  host: '$host_in_file'\n";
  close $config;

  local %ENV = (%ENV, DANCER_ENVDIR => $dir, DANCER_ENVIRONMENT => 'deployment', %env);
  delete @ENV{ grep { not exists $env{$_} }
    qw/ND_TEST_IS_CHILD NETDISCO_DB_HOST_WITH_OPTIONS NETDISCO_DB_HOST PGHOST NETDISCO_DB_PORT PGPORT NETDISCO_DB_NAME
       NETDISCO_DBNAME PGDATABASE NETDISCO_DB_USER PGUSER NETDISCO_DB_PASS PGPASSWORD NETDISCO_DB_TENANT/ };
  return scalar `$^X -Ilib $dir/child.pl 2>&1`;
}

is dsn_of_child("db.example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com;$options PGHOST=db.example.com\n",
  'configuration__started_by_a_netdisco_program__keeps_the_options_of_database_host';

is dsn_of_child("db.example.com;$options", PGPORT => 5433),
  "child dbi:Pg:dbname=netdisco;host=db.example.com;$options;port=5433 PGHOST=db.example.com\n",
  'configuration__started_by_a_netdisco_program_with_a_port__keeps_options_and_port';

is dsn_of_child("db.example.com;port=5433;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com;$options;port=5433 PGHOST=db.example.com\n",
  'configuration__started_by_a_netdisco_program_with_a_port_in_the_file__names_the_port_once';

# what an earlier Netdisco program left in the environment is not passed on
is dsn_of_child('db.example.com', NETDISCO_DB_HOST_WITH_OPTIONS => "db.example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com PGHOST=db.example.com\n",
  'configuration__options_inherited_with_no_host_in_the_environment__are_not_passed_on';

is dsn_of_child('other.example.com', NETDISCO_DB_HOST => "db.example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com;$options PGHOST=db.example.com\n",
  'configuration__started_by_a_netdisco_program__keeps_the_options_of_NETDISCO_DB_HOST';

is dsn_of_child('db.example.com', NETDISCO_DB_HOST_WITH_OPTIONS => "elsewhere.example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com PGHOST=db.example.com\n",
  'configuration__options_kept_for_another_host__are_not_used';

is dsn_of_child('db2.example.com', NETDISCO_DB_HOST => 'db',
    NETDISCO_DB_HOST_WITH_OPTIONS => "db2.example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db PGHOST=db\n",
  'configuration__options_kept_for_a_host_that_starts_alike__are_not_used';

is dsn_of_child('db.example.com', NETDISCO_DB_HOST => 'db.example.com',
    NETDISCO_DB_HOST_WITH_OPTIONS => "db-example.com;$options"),
  "child dbi:Pg:dbname=netdisco;host=db.example.com PGHOST=db.example.com\n",
  'configuration__host_is_compared_as_text__not_as_a_pattern';

# as before: a host in the environment replaces the file's host and its options
is dsn_of_child("db.example.com;port=5433;$options",
    NETDISCO_DB_HOST => 'db.example.com', NETDISCO_DB_PORT => 5432),
  "child dbi:Pg:dbname=netdisco;host=db.example.com;port=5432 PGHOST=db.example.com\n",
  'configuration__same_host_in_the_environment__does_not_take_the_options_of_the_file';

is dsn_of_child("db.example.com;$options", NETDISCO_DB_HOST => 'other.example.com'),
  "child dbi:Pg:dbname=netdisco;host=other.example.com PGHOST=other.example.com\n",
  'configuration__another_host_in_the_environment__is_used_in_place_of_the_file';

# removed from the environment once read, and needed again by the second start
is dsn_after_restart('db.example.com', NETDISCO_DOMAIN => 'discover'),
  "second dbi:Pg:dbname=netdisco;host=db.example.com PGHOST=db.example.com NETDISCO_DOMAIN=discover\n",
  'backend_restart__NETDISCO_DOMAIN_set__is_seen_by_the_second_start';

done_testing;
