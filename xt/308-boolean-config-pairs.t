#!/usr/bin/env perl

# In the short form of a configuration override, name=value, the words true and
# false become 1 and 0.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::Configuration qw/split_params_to_config parse_params_to_config/;
use Dancer qw/:script !pass/;

config->{logger} = 'null';

sub overrides { return (split_params_to_config(shift))[1] }

my @cases = (
  ['false',         'no_auth=false',               { no_auth => 0 }],
  ['true',          'no_auth=true',                { no_auth => 1 }],
  ['capitals',      'no_auth=False,behind_proxy=TRUE', { no_auth => 0, behind_proxy => 1 }],
  ['last_of_two',   'snmptimeout=5,no_auth=false', { snmptimeout => 5, no_auth => 0 }],
  ['in_with',       '{"value":"x","with":"no_auth=false"}', { no_auth => 0 }],
  # as in a value read from a file
  ['true_and_newline',  "no_auth=true\n",         { no_auth => 1 }],
  ['false_and_newline', "no_auth=false\n",        { no_auth => 0 }],
  ['spaces',            'no_auth= false ',         { no_auth => 0 }],
  ['windows_line_end',  "no_auth=false\r\n",      { no_auth => 0 }],
  ['number',        'no_auth=0',                   { no_auth => 0 }],
  ['part_of_text',  'domain_suffix=.false.example.com,login_logo=/true',
    { domain_suffix => '.false.example.com', login_logo => '/true' }],
);
foreach my $case (@cases) {
  my ($name, $text, $expected) = @$case;
  is_deeply overrides($text), $expected, "split_params_to_config__${name}__gives_the_value";
}

is +(split_params_to_config('false'))[0], 'false',
  'split_params_to_config__only_false__is_a_parameter_and_unchanged';

foreach my $name (qw/no_auth trust_x_remote_user discover_neighbors/) {
  config->{$name} = 1;
  parse_params_to_config("$name=false");
  ok !setting($name), "parse_params_to_config__${name}_false__switches_it_off";
}

done_testing;
