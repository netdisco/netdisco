#!/usr/bin/env perl

use strict;
use warnings;

# Domain names repeat (two domains can both be called "grey"), and the numeric
# id is not for users, so every surface labels a domain with its name plus the
# reason its VRFs share it. CI has no database, so the pure label builder and
# the row attach are tested directly; the query that feeds them is not.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Util::L3Domain;

my $L = \&App::Netdisco::Util::L3Domain::l3_domain_label;
subtest 'l3_domain_label__manual_key__set_by_vrf_domains' => sub {
  is $L->('CUSTOMER-A', 'manual:CUSTOMER-A', 'vrf_domains CUSTOMER-A'), 'CUSTOMER-A (set by vrf_domains)';
  is $L->('CUSTOMER-A', 'manual:CUSTOMER-A', 'joined with CUSTOMER-A by vrf_domains'), 'CUSTOMER-A (set by vrf_domains)';
};
subtest 'l3_domain_label__isid_key__isid_number' => sub {
  is $L->('grey', 'isid:30004', 'shared L3 I-SID 30004'), 'grey (I-SID 30004)';
};
subtest 'l3_domain_label__name_key__same_name' => sub {
  is $L->('grey', 'name:grey', 'same name grey'), 'grey (same name)';
};
subtest 'l3_domain_label__rt_equal_sets__listed_once' => sub {
  is $L->('grey', 'rt:64512:34/64512:34', 'same route targets import 64512:34 export 64512:34'),
    'grey (route targets 64512:34)';
};
subtest 'l3_domain_label__rt_different_sets__both_directions' => sub {
  is $L->('red', 'rt:64512:30,64512:31/64512:30', 'same route targets import 64512:30,64512:31 export 64512:30'),
    'red (route targets import 64512:30, 64512:31 export 64512:30)';
};
subtest 'l3_domain_label__rt_one_side_empty__that_side_only' => sub {
  is $L->('red', 'rt:64512:30/', 'same route targets import 64512:30 export '), 'red (route targets import 64512:30)';
  is $L->('red', 'rt:/64512:30', 'same route targets import  export 64512:30'), 'red (route targets export 64512:30)';
};
subtest 'l3_domain_label__rt_over_three__first_three_plus_more' => sub {
  my $five = join ',', map { "64512:$_" } 1 .. 5;
  is $L->('big', "rt:$five/$five", "same route targets import $five export $five"),
    'big (route targets 64512:1, 64512:2, 64512:3 +2 more)';
  my $four = join ',', map { "64512:$_" } 1 .. 4;
  is $L->('big', "rt:$four/$four", "same route targets import $four export $four"),
    'big (route targets 64512:1, 64512:2, 64512:3 +1 more)';
};
subtest 'l3_domain_label__rt_exactly_three__no_more_suffix' => sub {
  my $three = join ',', map { "64512:$_" } 1 .. 3;
  is $L->('grey', "rt:$three/$three", "same route targets import $three export $three"),
    'grey (route targets 64512:1, 64512:2, 64512:3)';
};
subtest 'l3_domain_label__rt_four_imports_one_export__each_side_capped' => sub {
  my $four = join ',', map { "64512:$_" } 1 .. 4;
  is $L->('big', "rt:$four/64512:9", "same route targets import $four export 64512:9"),
    'big (route targets import 64512:1, 64512:2, 64512:3 +1 more export 64512:9)';
};
subtest 'l3_domain_label__rt_digest_key__targets_from_reason' => sub {
  is $L->('big', 'rt:md5:0123456789abcdef', 'same route targets import 64512:1 export 64512:1'),
    'big (route targets 64512:1)';
};
subtest 'l3_domain_label__rt_reason_unparsable__plain_route_targets' => sub {
  is $L->('red', 'rt:64512:30/64512:30', undef), 'red (route targets)';
  is $L->('red', 'rt:64512:30/64512:30', 'something else'), 'red (route targets)';
};
subtest 'l3_domain_label__unknown_or_missing_key__name_alone' => sub {
  is $L->('red', 'red', 'same name red'), 'red';
  is $L->('red', undef, undef), 'red';
};
subtest 'attach_domain_labels__rows__domain_from_map_or_not_grouped' => sub {
  my $rows = [ { domain_id => 7, vrf => 'red' }, { domain_id => undef, vrf => 'x' }, { domain_id => 99, vrf => 'y' } ];
  my $out = App::Netdisco::Util::L3Domain::attach_domain_labels($rows, { 7 => 'red (I-SID 30001)' });
  is_deeply [ map { $_->{domain} } @$out ], [ 'red (I-SID 30001)', 'not grouped', 'not grouped' ];
  is_deeply [ sort keys %{ $out->[0] } ], [qw/domain domain_id vrf/], 'no other key added';
  ok !exists $rows->[0]{domain}, 'input rows untouched';
};

done_testing;
