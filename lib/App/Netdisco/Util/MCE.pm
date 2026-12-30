package App::Netdisco::Util::MCE;

use strict;
use warnings;

use MCE::Util ();

use base 'Exporter';
our @EXPORT = qw/prctl parse_max_workers/;

sub prctl { $0 = shift }

sub parse_max_workers {
  my $max = shift;
  return 0 if !defined $max;
  $max =~ s/^\s+|\s+$//g;

  if ($max =~ /^auto(?:$|\s*([\-\+\/\*])\s*(.+)$)/i) {
      my $ncpu = MCE::Util::get_ncpu() || 0;

      # plain AUTO used to come back as the text 'AUTO', which the worker queues
      # counts as no workers, so a backend set to it started none. an operand
      # of 0 ('AUTO + 0') is still an operand.
      $max = (defined $1)
        ? _scale_ncpu($ncpu, $1, $2)
        : $ncpu;
  }

  return $max || 0;
}

# the forms MCE itself documents: auto, auto*1.5, auto/2.0, auto+3, auto-1.
# unlike MCE, plain auto is not held to 8, the same as the forms with arithmetic
sub _scale_ncpu {
  my ($ncpu, $op, $operand) = @_;
  return 0 unless $operand =~ m/^(\d+(?:\.\d*)?|\.\d+)\s*$/;
  my $num = $1;

  my $scaled = ($op eq '+') ? $ncpu + $num
             : ($op eq '-') ? $ncpu - $num
             : ($op eq '*') ? $ncpu * $num
             : ($num == 0)  ? 0
             :                $ncpu / $num;

  return int($scaled + 0.5);
}

1;
