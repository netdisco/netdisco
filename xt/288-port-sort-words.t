#!/usr/bin/env perl

# sort_port splits names such as port-channel45 without a pattern. It must find the
# same parts as the pattern, which is kept here to compare with.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Util::Web 'sort_port';

my $PATTERN = qr{^([^:\/.]+)[-\ :\/\.]+([^:\/.0-9]+)(\d+)?$};
my @PIECES  = ('-', ' ', ':', '/', '.', 'a', 'b', '5', '0');

sub shown { return join '|', map { $_ // '~' } @_ }

srand 97;
my @differ = ();
foreach (1 .. 30_000) {
  my $name = join '', map { $PIECES[ rand @PIECES ] } 1 .. 1 + rand 9;
  my @old = $name =~ $PATTERN;
  my @new = App::Netdisco::Util::Web::_word_char_word($name);
  push @differ, $name if shown(@old) ne shown(@new);
}
is_deeply \@differ, [], 'wordCharWord__random_names__gives_what_the_pattern_did';
is shown(App::Netdisco::Util::Web::_word_char_word('port-channel45')), 'port|channel|45',
  'wordCharWord__port_channel__is_split';

{
  # the pattern would need hours for this
  local $SIG{ALRM} = sub { die "too slow\n" };
  alarm 20;
  my $done = eval { sort_port(('-' x 20_000) . '5-', 'a-b1'); 1 };
  alarm 0;
  ok $done, 'sortPort__long_run_of_dashes__returns_promptly';
}

done_testing;
