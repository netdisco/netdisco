#!/usr/bin/env perl

# A property rule reads a column of a stored row, and no other method of it.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Util::Permission 'check_acl';

my %called;
{ package FakeRow;
  sub new { return bless { vendor => 'cisco', ip => '192.0.2.1' }, shift }
  sub has_column { return exists $_[0]->{ $_[1] } }
  sub ip { $_[0]->{ip} } sub vendor { $_[0]->{vendor} }
  sub delete { $called{delete}++; return 1 }
  sub update { $called{update}++; return $_[0] }
}

my $row = FakeRow->new;

ok  check_acl($row, ['vendor:cisco']), 'checkAcl__rule_on_a_column__matches';
ok !check_acl($row, ['vendor:juniper']), 'checkAcl__rule_on_a_column_with_another_value__does_not_match';
ok  check_acl($row, ['!vendor:juniper']), 'checkAcl__negated_rule_on_a_column__matches';

foreach my $rule ('delete:.*', 'delete:', 'update:.*', '!delete:nothing') {
  %called = ();
  my $matched = check_acl($row, [$rule]);
  is_deeply \%called, {}, "checkAcl__rule_${rule}__calls_no_method";
  ok !$matched, "checkAcl__rule_${rule}__does_not_match" unless $rule =~ m/^!/;
}

my $device = App::Netdisco::DB->connect('dbi:Pg:dbname=none', '', '')
  ->resultset('Device')->new_result({ ip => '192.0.2.1', vendor => 'cisco' });
ok  check_acl($device, ['vendor:cisco']), 'checkAcl__column_of_a_Device_row__matches';
ok !check_acl($device, ['in_storage:.*']), 'checkAcl__method_of_a_Device_row__does_not_match';

done_testing;
