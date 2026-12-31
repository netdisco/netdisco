#!/usr/bin/env perl

# The backend starts itself again under ulimit, so that each process has a memory
# limit.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; delete $ENV{NETDISCO_MEMORY_LIMIT} }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Backend::MemoryLimit qw/limit_memory memory_limit_kib/;
use Dancer qw/:script !pass/;

config->{logger} = 'null';
setting('workers')->{memory_limit} = 2048;
is memory_limit_kib(), 2048 * 1024, 'memory_limit_kib__megabytes_in_config__returns_kib';

foreach my $none (undef, 0, '', 'lots', -1) {
  setting('workers')->{memory_limit} = $none;
  is memory_limit_kib(), undef,
    'memory_limit_kib__' . ($none // 'undef') . '__returns_undef';
}

# runs a command through limit_memory in a child process
sub output_of {
  my ($megabytes, $shell_first, @command) = @_;
  my $pid = open my $out, '-|';
  die "cannot fork: $!" unless defined $pid;
  if (not $pid) {
    setting('workers')->{memory_limit} = $megabytes;
    open STDERR, '>&', \*STDOUT;
    limit_memory('/bin/sh', '-c', "$shell_first exec \"\$@\"", 'sh', @command);
    print 'not started again';
    require POSIX; close STDOUT; POSIX::_exit(0);
  }
  local $/;
  my $text = <$out>;
  close $out;
  return $text;
}

is output_of(0, '', 'echo', 'x'), 'not started again',
  'limit_memory__no_limit__returns';
like output_of(700, '', '/bin/sh', '-c', 'echo "$NETDISCO_MEMORY_LIMIT $1"', 'sh', 'a b'),
  qr/^(?:716800|failed) a b$/, 'limit_memory__limit__runs_the_command_with_its_arguments';

SKIP: {
  skip 'ulimit -v does not limit memory on this system', 4 unless $^O eq 'linux';

  is output_of(700, '', '/bin/sh', '-c', 'ulimit -S -v; ulimit -H -v'), "716800\nunlimited\n",
    'limit_memory__limit__sets_the_soft_limit_alone';

  my $eat = 'my @x; for my $i (1 .. 60) { my $s = chr(65 + $i % 26) x (1e7 + $i);'
    . ' substr($s, $_ * 4096, 1) = "z" for 0 .. 2000; push @x, $s } print "all of it"';
  like output_of(300, '', $^X, '-e', $eat), qr/^Out of memory/,
    'limit_memory__process_over_the_limit__cannot_have_the_memory';
  is output_of(3000, '', $^X, '-e', $eat), 'all of it',
    'limit_memory__process_under_the_limit__is_left_alone';

  # uses the copy of share/ made above, as exec would leave one of its own behind
  my ($share) = grep { not ref $_ and -d "$_/auto/share/dist/App-Netdisco" } @INC;
  my $lower = `ulimit -S -v 409600; $^X -Ilib -I$share -Mstrict -e 'BEGIN { \$ENV{DANCER_ENVDIR} = "/dev/null" }
    use App::Netdisco; use Dancer ":script";
    use App::Netdisco::Backend::MemoryLimit "limit_memory"; setting("workers")->{memory_limit} = 2048;
    limit_memory("/bin/sh", "-c", "ulimit -S -v")' 2>/dev/null`;
  is $lower, "409600\n", 'limit_memory__lower_limit_in_force__stays';
}

{
  my @warnings;
  no warnings 'redefine';
  local *App::Netdisco::Backend::MemoryLimit::warning = sub { push @warnings, @_ };
  setting('workers')->{memory_limit} = 700;

  local $ENV{NETDISCO_MEMORY_LIMIT} = '716800';
  limit_memory('/bin/false');
  is_deeply \@warnings, [], 'limit_memory__applied_before__returns_in_silence';
  ok !exists $ENV{NETDISCO_MEMORY_LIMIT},
    'limit_memory__applied_before__leaves_no_mark_for_child_processes';

  $ENV{NETDISCO_MEMORY_LIMIT} = 'failed';
  limit_memory('/bin/false');
  like $warnings[0], qr/cannot limit the memory/, 'limit_memory__system_refused__warns_and_returns';
}

# xt/00-compile-*.t checks the program with perl -c, and must not start it
like do { open my $fh, '<', 'bin/netdisco-backend-fg' or die $!; local $/; <$fh> },
  qr/^\s*limit_memory\(.*\) unless \$\^C;$/m,
  'netdisco_backend_fg__syntax_check__does_not_start_the_backend';

done_testing;
