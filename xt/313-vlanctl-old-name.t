#!/usr/bin/env perl

# vlanctl is the old name of portctl_native_vlan. Whichever says no counts.

use strict;
use warnings;

use Test::More 0.88;
use JSON::PP ();

# the names are settled as the configuration loads, so once for each process
sub native_vlan_with {
  my %settings = @_;
  local $ENV{DANCER_ENVDIR} = '/dev/null';
  local $ENV{NETDISCO_WITH_CONFIGURATION} = JSON::PP->new->allow_nonref->encode(\%settings);
  my $script = q{use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };}
    . q{ use App::Netdisco; use Dancer ':script';}
    . q{ print 'native=', (setting('portctl_native_vlan') ? 1 : 0), ' old=', (exists config->{vlanctl} ? 1 : 0);};
  open my $out, '-|', $^X, (map { "-I$_" } @INC), '-e', $script or die "cannot run perl: $!";
  my $answer = do { local $/; <$out> };
  close $out;
  return $answer;
}

my ($yes, $no) = (JSON::PP::true(), JSON::PP::false());
my @cases = (
  ['as_shipped',       1],
  ['new_off',          0, portctl_native_vlan => $no],
  ['new_off_old_on',   0, portctl_native_vlan => $no, vlanctl => $yes],
  ['old_off',          0, vlanctl => $no],
  ['new_on_old_off',   0, portctl_native_vlan => $yes, vlanctl => $no],
  ['old_on',           1, vlanctl => $yes],
  ['old_empty',        1, vlanctl => undef],
  # YAML reads these words as text
  ['old_word_no',      0, vlanctl => 'no'],
  ['old_word_off',     0, vlanctl => 'off'],
  ['old_word_False',   0, vlanctl => 'False'],
  ['new_on_old_word_no', 0, portctl_native_vlan => $yes, vlanctl => 'no'],
  ['old_word_yes',     1, vlanctl => 'yes'],
  ['old_word_on',      1, vlanctl => 'on'],
);
foreach my $case (@cases) {
  my ($name, $expected, @settings) = @$case;
  is native_vlan_with(@settings), "native=$expected old=0",
    "portctl_native_vlan__${name}__is_" . ($expected ? 'on' : 'off');
}

done_testing;
