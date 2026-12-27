#!/usr/bin/env perl

use strict;
use warnings;

our @COMMANDS;
BEGIN {
  $ENV{DANCER_ENVDIR} = '/dev/null';
  # before the workers compile, so that a command one tries to run is recorded
  # here and not started
  *CORE::GLOBAL::system = sub { push @COMMANDS, "@_"; return 0 };
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use File::Temp ();
use File::Path 'make_path';
use File::Spec::Functions qw/catdir catfile/;
use File::Slurper 'write_binary';
use IO::Compress::Gzip 'gzip';

use App::Netdisco;
use App::Netdisco::Backend::Job;
use App::Netdisco::Worker::Plugin::LoadMIBs ();
use App::Netdisco::Worker::Plugin::LoadMIBsFromOIDs ();

use Try::Tiny;
use Dancer qw/:moose :script !pass/;
use Dancer::Logger::Capture ();

# Capture rather than print: the guard reports its refusal at error level, so a
# clean run would otherwise show it every time. Subtest 1 reads the trap, which
# is the only coverage of the error() call. DANCER_DEBUG restores the console.
my $CONFIG = config();
$CONFIG->{logger} = ($ENV{'DANCER_DEBUG'} ? 'console' : 'capture');
$CONFIG->{log} = 'debug';
Dancer::Logger->init($CONFIG->{logger}, $CONFIG);

# The schema is replaced with a stand-in that records the statements it is asked
# for and returns nothing, so this file needs no database, like the rest of xt/.
# The blocks after the guard are therefore proved entered, not proved to work.
# ND2_DB_ROLLBACK is not an alternative: Runner.pm opens its transaction guard
# through its own schema, which this does not cover, and the file would then
# need a live server. our() is a lexical alias, so the packages below can use
# @STATEMENTS unqualified.
our @STATEMENTS = ();

# Set by the third subtest to make a block after the guard fail, which is the
# situation the worker's add_status call exists for.
our $BREAK_LATER_BLOCKS = 0;

# Set to make the stand-in refuse the rows, which PostgreSQL does at their end.
our $REJECT_ROWS = 0;

{
  package FakeResultSet;
  sub new        { bless { name => $_[1] }, $_[0] }
  sub delete     { push @STATEMENTS, "delete $_[0]{name}"; return 0 }
  sub populate   { push @STATEMENTS, "populate $_[0]{name} " . scalar @{ $_[1] }; return 1 }
  sub search     { return $_[0] }
  sub distinct   { return $_[0] }
  sub get_column { return $_[0] }
  sub all        { return () }
  sub count      { return 0 }
}

{
  package FakeSchema;
  sub resultset {
    push @STATEMENTS, "resultset $_[1]";
    die "simulated failure in a later block\n"
      if $BREAK_LATER_BLOCKS and $_[1] eq 'DeviceBrowser';
    return FakeResultSet->new($_[1]);
  }
  sub txn_do {
    push @STATEMENTS, 'begin';
    my @result = eval { $_[1]->() };
    if (my $exception = $@) { push @STATEMENTS, 'rollback'; die $exception }
    push @STATEMENTS, 'commit';
    return @result;
  }
  sub storage   { return $_[0] }
  sub dbh_do    { return $_[1]->($_[0], bless {}, 'FakeDbh') }
}

{
  package FakeDbh;
  sub do             { push @STATEMENTS, "do $_[1]"; return 1 }
  sub pg_putcopydata { push @STATEMENTS, "row $_[1]"; return 1 }
  sub pg_putcopyend  {
    push @STATEMENTS, 'copy end';
    die "simulated rejected row\n" if $REJECT_ROWS;
    return 1;
  }
}

# The plugin must already be loaded, hence the use above: its own
# "use Dancer::Plugin::DBIC 'schema'" would otherwise install the real schema
# after this assignment and undo it.
{
  no warnings 'redefine';
  *App::Netdisco::Worker::Plugin::LoadMIBsFromOIDs::schema = sub { bless {}, 'FakeSchema' };
  *App::Netdisco::Worker::Plugin::LoadMIBs::schema = sub { bless {}, 'FakeSchema' };
  # the runner reads ACL settings for each job, and takes a failure as having none
  *App::Netdisco::Util::ManagedConfig::schema = sub { die "no database here\n" };
}

{
  package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

# netdisco-mibs 4.054 onwards ships EXTRAS/reports as git-lfs pointer stubs,
# because GitHub tag archives do not resolve LFS. The files exist and parse to
# nothing, which is the silent case: 4.053 shipped no *_oids files at all, so
# the read dies before ever reaching the guard.
#
# juniper_oids is here so the line count can tell the dedupe apart from dropping
# @maps altogether: without it every file is one of the three hardcoded names
# and both regressions read the same number of lines. It is reached through the
# *_oids glob, so a TMPDIR containing a dot drops it (see LoadMIBsFromOIDs.pm:29) and
# the count assertion fails rather than passing for the wrong reason.
sub mibhome_with_lfs_stubs {
  my $home = File::Temp->newdir();
  my $reports = catfile("$home", 'EXTRAS', 'reports');
  make_path($reports);
  foreach my $report (qw/rfc_oids net-snmp_oids cisco_oids juniper_oids/) {
      open my $fh, '>', catfile($reports, $report) or die $!;
      print {$fh} "version https://git-lfs.github.com/spec/v1\n"
                . "oid sha256:0000000000000000000000000000000000000000000000000000000000000000\n"
                . "size 12345\n";
      close $fh;
  }
  return $home;
}

# A parseable report line: oid, MIB::leaf, type, access, index, status, enum, descr.
sub mibhome_with_valid_reports {
  my $home = File::Temp->newdir();
  my $reports = catfile("$home", 'EXTRAS', 'reports');
  make_path($reports);
  foreach my $report (qw/rfc_oids net-snmp_oids cisco_oids/) {
      open my $fh, '>', catfile($reports, $report) or die $!;
      print {$fh} ".1.3.6.1.2.1.1.1,SNMPv2-MIB::sysDescr,OCTET STRING,"
                . "read-only,,current,,A textual description of the entity\n";
      close $fh;
  }
  return $home;
}

sub run_loadmibs {
  my ($mibhome, $vendor) = @_;
  @STATEMENTS = ();
  config->{'mibhome'} = "$mibhome";
  # subaction, not extra: extra is a read-only alias for it (Job.pm:229) and is
  # not a constructor slot, so Moo drops it and the vendor branch never runs.
  my $job = App::Netdisco::Backend::Job->new({
    job => 0, action => 'loadmibsfromoids', ($vendor ? (subaction => $vendor) : ()) });
  try { MyWorker->new()->run($job) } catch { diag "unexpected exception: $_" };
  return $job;
}

subtest 'loadmibs__reports_are_lfs_stubs__refuses_without_deleting' => sub {
    my $job = run_loadmibs( mibhome_with_lfs_stubs() );

    is $job->status, 'error',
      'the job reports failure rather than success'
      or diag $job->log;

    like $job->log, qr/refusing to empty snmp_object/,
      'and says the table was deliberately left alone';

    # error() rather than the status list, because that is the only thing a
    # --quiet operator sees: netdisco-do raises the log level to error, which
    # suppresses both add_status's debug line and its own closing status line.
    SKIP: {
        skip 'console logger in use under DANCER_DEBUG', 1 if $ENV{'DANCER_DEBUG'};
        ok scalar(grep { $_->{level} eq 'error'
                         and $_->{message} =~ m/refusing to empty snmp_object/ }
                  @{ Dancer::Logger::Capture->trap->read }),
          'and logged the refusal at error level';
    }

    # Four files at three lines each, read once. Reverting the dedupe gives 21
    # because the glob repeats the three hardcoded names; dropping @maps gives
    # 9 because juniper_oids is only reachable through the glob.
    like $job->log, qr/\bread 12 lines\b/,
      'each report file was read exactly once';

    # Anchored, so a future line that merely counts the preserved rows does not
    # read as a delete.
    is_deeply [ grep { m/^(?:delete|populate) SNMPObject/ } @STATEMENTS ], [],
      'the load branch never touched snmp_object'
      or diag join "\n", @STATEMENTS;

    # Only the load is skipped. Promotion reads the table the refusal just
    # preserved; the legacy upgrade is unrelated work that should not become
    # collateral damage. The count tells the two blocks apart, which their
    # resultset names cannot, and is one per txn_do block: change it only on
    # purpose.
    is scalar(grep { m/^resultset DeviceBrowser/ } @STATEMENTS), 2,
      'snapshot promotion and the legacy upgrade both still ran'
      or diag join "\n", @STATEMENTS;

    # A stand-in that has fallen behind the worker's resultset calls dies in a
    # later block, and finalise_status prefers the earliest error, so the
    # refusal keeps status and log. Drift in the last stand-in method reaches
    # only this assertion, which is what earns it its place. Vacuous on an empty
    # status list, which the refusal assertion above rules out: the status
    # assertion cannot, because finalise_status falls back to error on an empty
    # list.
    is_deeply [ grep { $_->status eq 'error'
                       and ($_->log // '') !~ m/refusing to empty snmp_object/ }
                @{ $job->_statuslist } ], [],
      'the refusal is the only error, so nothing after the guard failed'
      or diag join "\n", map { $_->log // '' } @{ $job->_statuslist };
};

subtest 'loadmibs__reports_parse_to_objects__does_not_refuse' => sub {
    my $job = run_loadmibs( mibhome_with_valid_reports() );

    is $job->status, 'done',
      'the job succeeds'
      or diag $job->log;

    unlike $job->log, qr/refusing to empty snmp_object/,
      'the guard does not fire when objects were parsed';

    is_deeply [ grep { m/^(?:delete|populate) SNMPObject/ } @STATEMENTS ],
      [ 'delete SNMPObject', 'populate SNMPObject 1' ],
      'the table is replaced, in that order'
      or diag join "\n", @STATEMENTS;
};

# The worker records the refusal as the job's outcome the moment it decides,
# rather than only returning it at the end, because the blocks after the guard
# act on other tables and can fail on their own. Without that, the exception
# below would become the outcome and the refusal would never reach the operator.
subtest 'loadmibs__a_later_block_dies__still_reports_the_refusal' => sub {
    local $BREAK_LATER_BLOCKS = 1;
    my $job = run_loadmibs( mibhome_with_lfs_stubs() );

    like $job->log, qr/refusing to empty snmp_object/,
      'the refusal is the outcome, not the later failure'
      or diag join "\n", map { $_->log // '' } @{ $job->_statuslist };

    ok scalar(grep { ($_->log // '') =~ m/simulated failure/ }
                  @{ $job->_statuslist }),
      'and the later failure was recorded rather than swallowed'
      or diag join "\n", map { $_->log // '' } @{ $job->_statuslist };
};

subtest 'loadmibs__a_vendor_that_is_not_a_report_name__is_refused_before_any_delete' => sub {
  my $home = mibhome_with_valid_reports();
  open my $fh, '>', catfile("$home", 'EXTRAS', 'escape_oids') or die $!;
  print {$fh} ".1.3.6.1.4.1.9999.1,ESCAPE-MIB::outside,OCTET STRING,"
            . "read-only,,current,,outside the reports directory\n";
  close $fh;

  my $job = run_loadmibs($home, '../escape');
  is $job->status, 'error', 'the job is refused';
  like $job->log, qr/before "_oids"/, 'the message says what to pass instead';
  is_deeply [ grep { m/^(?:delete|populate) / } @STATEMENTS ], [],
    'nothing is deleted or loaded';
};

subtest 'loadmibs__a_vendor_with_a_hyphen__is_loaded' => sub {
  my $home = mibhome_with_valid_reports();
  my $job = run_loadmibs($home, 'net-snmp');
  is $job->status, 'done', 'a real report name with a hyphen is accepted';
};

subtest 'loadmibs__no_vendor__loads_every_report_as_before' => sub {
  my $job = run_loadmibs(mibhome_with_valid_reports());
  is $job->status, 'done', 'the all-vendors path is unchanged';
};

# The loadmibs action reads the object table that netdisco-mibs ships ready
# made. The layout is the one its update_maps.yml workflow writes. The stand-in
# proves which statements and rows are sent, not that PostgreSQL takes them.
my $DELETE = q{DELETE FROM "snmp_object"};
my $COPY   = q{COPY snmp_object (oid, oid_parts, mib, leaf, "type", "access",}
           . q{ "index", num_children, status, enum, descr) FROM stdin};
my $ROW    = join("\t", '.1.3.6.1.2.1.1.1', '{1,3,6,1,2,1,1,1}', 'SNMPv2-MIB',
               'sysDescr', 'OCTET STRING', 'read-only', '{}', 0, 'current',
               '{}', "caf\x{e9} \x{2713}") . "\n";

sub gzipped {
  my $text = shift;
  utf8::encode($text);
  gzip(\$text => \my $bytes);
  return $bytes;
}

# enough rows, all different, that half of the file ends among them
sub gzipped_many_rows {
  my @rows = map { $ROW =~ s/sysDescr/sprintf 'leaf%s', $_ * 7919/er } 1 .. 20_000;
  return gzipped("$DELETE;\n$COPY;\n" . join('', @rows) . "\\.\n");
}

sub run_bundle {
  my ($bytes, %opt) = @_;
  my $tmp = File::Temp->newdir();
  my $mibhome = catdir("$tmp", ($opt{home} || 'mibs'));
  make_path(catdir($mibhome, 'EXTRAS', 'sql'));
  write_binary(catfile($mibhome, 'EXTRAS', 'sql', 'netdisco-mibs-snmp-object.sql.gz'), $bytes);

  @STATEMENTS = @COMMANDS = ();
  Dancer::Logger::Capture->trap->read; # empties it
  config->{'mibhome'} = $mibhome;
  my $job = App::Netdisco::Backend::Job->new({ job => 0, action => 'loadmibs' });
  try { MyWorker->new()->run($job) } catch { diag "unexpected exception: $_" };
  is_deeply \@COMMANDS, [], 'no command is run';
  return $job;
}

# what the load sent, without the two snapshot blocks after it
sub sent {
  my @sent = grep { not m/^resultset / } @STATEMENTS;
  my @after = splice @sent, -4;
  is_deeply \@after, [ qw/begin commit/ x 2 ], 'both snapshot blocks ran';
  return \@sent;
}

# netdisco-do --quiet shows errors only, and the job itself reports success
sub logs_the_failure_only {
  my ($job, $reason) = @_;
  is $job->status, 'done', 'the job still succeeds' or diag $job->log;
  SKIP: {
    skip 'console logger in use under DANCER_DEBUG', 1 if $ENV{'DANCER_DEBUG'};
    my @errors = map { $_->{message} } grep { $_->{level} eq 'error' }
                 @{ Dancer::Logger::Capture->trap->read };
    ok((@errors == 1 and $errors[0] =~ m/failed to load .+: $reason/s),
      'one error is logged, with the reason') or diag explain \@errors;
  }
}

subtest 'loadmibs_bundle__valid__replaces_the_table_with_its_rows' => sub {
  my $job = run_bundle(gzipped("$DELETE;\n$COPY;\n$ROW$ROW\\.\n"));

  is $job->status, 'done', 'the job succeeds' or diag $job->log;
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", "row $ROW", "row $ROW", 'copy end', 'commit' ],
    'the delete, the copy and each row as characters, without the terminator';
};

subtest 'loadmibs_bundle__mibhome_has_shell_characters__loads_as_any_other' => sub {
  my $job = run_bundle(gzipped("$DELETE;\n$COPY;\n$ROW\\.\n"),
    home => q{it's $(a) "mib" home;});

  is $job->status, 'done', 'the job succeeds' or diag $job->log;
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", "row $ROW", 'copy end', 'commit' ],
    'the rows are loaded';
};

subtest 'loadmibs_bundle__another_statement__is_refused_before_the_delete' => sub {
  foreach my $text ("SELECT 1;\n$DELETE;\n$COPY;\n$ROW\\.\n",
                    "$DELETE;\n\\echo hello\n$COPY;\n$ROW\\.\n",
                    "$DELETE; SELECT 1;\n$COPY;\n$ROW\\.\n",
                    "$DELETE;\n") {
    my $job = run_bundle(gzipped($text));
    is $job->status, 'error', 'the job is refused';
    like $job->log, qr/is not the netdisco-mibs object table/, 'and says why';
    is_deeply \@STATEMENTS, [], 'the database is not touched';
  }
};

subtest 'loadmibs_bundle__text_after_the_rows__is_not_used' => sub {
  my $job = run_bundle(gzipped("$DELETE;\n$COPY;\n$ROW\\.\nSELECT 1;\n\\echo hello\n"));

  is $job->status, 'done', 'the job succeeds' or diag $job->log;
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", "row $ROW", 'copy end', 'commit' ],
    'only the rows are sent';
};

subtest 'loadmibs_bundle__no_terminator__loads_every_row' => sub {
  my $job = run_bundle(gzipped("$DELETE;\n$COPY;\n$ROW$ROW"));

  is $job->status, 'done', 'the job succeeds' or diag $job->log;
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", "row $ROW", "row $ROW", 'copy end', 'commit' ],
    'the end of the file ends the rows';
};

# a git clone without git-lfs has a pointer here
subtest 'loadmibs_bundle__is_an_lfs_stub__leaves_the_table_and_carries_on' => sub {
  my $job = run_bundle("version https://git-lfs.github.com/spec/v1\n");

  logs_the_failure_only($job, 'Header Error');
  is_deeply sent(), [], 'nothing is sent to the database';
};

subtest 'loadmibs_bundle__cut_short_before_the_rows__leaves_the_table_and_carries_on' => sub {
  my $job = run_bundle(substr gzipped("$DELETE;\n$COPY;\n$ROW\\.\n"), 0, 30);

  logs_the_failure_only($job, 'unexpected end of file');
  is_deeply sent(), [], 'nothing is sent to the database';
};

# The delete is not undone in the next three, and the rows already sent are.
# The copy must have ended first, or the connection cannot roll back.
subtest 'loadmibs_bundle__cut_short_among_the_rows__undoes_only_the_copy' => sub {
  my $whole = gzipped_many_rows();
  my $job = run_bundle(substr $whole, 0, length($whole) / 2);

  logs_the_failure_only($job, 'unexpected end of file');
  my @sent = @{ sent() };
  my @rows = grep { m/^row / } @sent;
  cmp_ok scalar @rows, '>', 0, 'some rows were sent';
  is_deeply [ grep { not m/^row / } @sent ],
    [ "do $DELETE", 'begin', "do $COPY", 'copy end', 'rollback' ], 'then undone';
};

subtest 'loadmibs_bundle__row_is_not_utf8__undoes_only_the_copy' => sub {
  gzip(\"$DELETE;\n$COPY;\ncaf\xe9\n\\.\n" => \my $bytes);
  my $job = run_bundle($bytes);

  logs_the_failure_only($job, 'the file is not valid UTF-8');
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", 'copy end', 'rollback' ], 'the copy is undone';
};

subtest 'loadmibs_bundle__database_rejects_a_row__undoes_only_the_copy' => sub {
  local $REJECT_ROWS = 1;
  my $job = run_bundle(gzipped("$DELETE;\n$COPY;\n$ROW\\.\n"));

  logs_the_failure_only($job, 'simulated rejected row');
  is_deeply sent(),
    [ "do $DELETE", 'begin', "do $COPY", "row $ROW", 'copy end', 'rollback' ],
    'the copy is undone';
};

done_testing;
