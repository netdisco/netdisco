#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;
use File::Spec::Functions qw/catdir catfile updir/;
use FindBin;
use File::Temp ();

# The text exposition format wants a backslash, a double quote and a line feed
# inside a label value written as \\, \" and \n. Every sample line is built
# by _sample, which escapes them.
#
# The escaping is checked on _sample directly. The last subtest then reads the
# route's whole reply, with every optional series switched on, and a tenant
# name and a faked schema that hold all three characters in every text
# column, and expects every sample line to be well formed.

my $envdir;
BEGIN {
  # As xt/94: the app refuses to build without a public directory, and the
  # route registers at load time only if metrics_path comes from a file.
  $ENV{DANCER_PUBLIC} ||= catdir($FindBin::Bin, updir(), 'share', 'public');
  $envdir = File::Temp->newdir(CLEANUP => 1);
  open my $env, '>', catfile("$envdir", 'testing.yml')
    or die "cannot write the test environment file: $!";
  print $env "metrics_path: '/xt-metrics'\n";
  close $env;
  $ENV{DANCER_ENVDIR} = "$envdir";
  $ENV{DANCER_ENVIRONMENT} = 'testing';
}

use Plack::Test;
use Plack::Util;
use HTTP::Request::Common;

my $psgi = catfile($FindBin::Bin, updir(), 'bin', 'netdisco-web-fg');
my $app  = eval { Plack::Util::load_psgi($psgi) };
BAIL_OUT("could not load $psgi: $@") unless $app;

# As xt/94, Dancer's keywords are not imported here.
sub setting { return Dancer::Config::setting(@_) }

my $sample = \&App::Netdisco::Web::Metrics::_sample;

subtest '_sample__a_plain_label_value__is_written_as_it_is' => sub {
  is $sample->('m', 3, tenant => 'netdisco', os => 'ios-xe 17.9'),
    qq(m{os="ios-xe 17.9",tenant="netdisco"} 3\n), 'labels sorted, value kept';
  is $sample->('m', 3), "m 3\n", 'no labels, no braces';
};

subtest '_sample__a_double_quote_in_a_label_value__is_escaped' => sub {
  is $sample->('m', 1, os => 'x"y'), qq(m{os="x\\"y"} 1\n), 'as backslash quote';
};

subtest '_sample__a_backslash_in_a_label_value__is_escaped' => sub {
  is $sample->('m', 1, os => 'x\\y'), qq(m{os="x\\\\y"} 1\n), 'as two backslashes';
};

subtest '_sample__a_line_feed_in_a_label_value__is_escaped' => sub {
  my $line = $sample->('m', 1, action => "x\ny");
  is $line, qq(m{action="x\\ny"} 1\n), 'as backslash n';
  is scalar(() = $line =~ m/\n/g), 1, 'so the sample stays on one line';
};

subtest '_sample__all_three_in_one_label_value__are_each_escaped_once' => sub {
  is $sample->('m', 1, vendor => qq(a\\"b\nc\\n)),
    qq(m{vendor="a\\\\\\"b\\nc\\\\n"} 1\n),
    'the backslash is escaped before the others add theirs';
};

subtest '_sample__an_undefined_label_value__is_written_empty' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  is $sample->('m', 1, backend => undef), qq(m{backend=""} 1\n), 'empty value';
  is scalar @warnings, 0, 'and no warning';
};

my $TEXT = qq(a\\"b\nc);

# A row whose every column reads as $TEXT, but for the ones the route does
# arithmetic on.
package FakeRow;
require Tie::Hash;
our @ISA = ('Tie::StdHash');
my %number = (cnt => 3, deferrals => 3, avg_duration => 1.5, duration => 1.5,
              started_epoch => 1700000000, elapsed => '00:00:45.2');
sub FETCH  { return $number{$_[1]} // $TEXT }
sub EXISTS { return 1 }

# Every query returns one such row, a count of 3, or one such column value.
package FakeRows;
use overload '0+' => sub { 3 }, '""' => sub { 3 }, fallback => 1;
sub new        { return bless {}, $_[0] }
sub get_column { return bless { column => 1 }, ref $_[0] }
sub count      { return 3 }
sub all {
  return $TEXT if $_[0]->{column};
  tie my %row, 'FakeRow';
  return \%row;
}
sub DESTROY  { }
sub AUTOLOAD { return $_[0] }

package main;

subtest 'metricsRoute__text_columns_holding_all_three__gives_well_formed_samples' => sub {
  no warnings qw/redefine once/;
  local *App::Netdisco::Web::Metrics::schema = sub { return FakeRows->new };

  setting('metrics_allow' => ['127.0.0.1']);
  setting('metrics_token' => '');
  # a second tenant, so that the tenant label holds the three characters too
  setting('tenant_databases' => [ { tag => $TEXT } ]);
  setting($_ => 1) for qw/metrics_job_duration_per_device metrics_ports_per_device
    metrics_macs_per_device metrics_neighbors_per_device metrics_vlans_per_device/;

  my $body = '';
  test_psgi $app, sub { $body = $_[0]->(GET '/xt-metrics')->content };

  my @declared = $body =~ m/^# TYPE (\S+) gauge$/mg;
  my @samples  = grep { length and not m/^#/ } split m/\n/, $body;

  my $label  = qr/[a-z_]+="(?:[^"\\]|\\\\|\\"|\\n)*"/;
  my @broken = grep { not m/\A[a-z_]+\{$label(?:,$label)*\} [0-9.]+\z/ } @samples;
  is scalar @broken, 0, 'every sample is a name, labels and a number on one line'
    or diag explain \@broken;

  my %sampled = map { (m/\A([a-z_]+)/ => 1) } @samples;
  is_deeply [sort keys %sampled], [sort @declared],
    'and every series the route declares has one';

  my $escaped = quotemeta 'a\\\\\\"b\\nc';
  my %escaped = map { (m/\A([a-z_]+)/ => 1) } grep { m/tenant="$escaped"/ } @samples;
  is_deeply [sort keys %escaped], [sort @declared],
    'and has one for the tenant, its name escaped';
};

done_testing;
