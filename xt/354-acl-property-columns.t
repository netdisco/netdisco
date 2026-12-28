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

foreach my $rule ('delete:.*', 'update:.*') {
  %called = ();
  ok !check_acl($row, [$rule]), "checkAcl__rule_${rule}__does_not_match";
  is_deeply \%called, {}, "checkAcl__rule_${rule}__calls_no_method";
}

# a name that is not a column is a missing property, as a misspelled name is:
# an empty pattern and a negated rule match it (#1348)
foreach my $rule ('delete:', '!delete:nothing', 'nosuch:', '!nosuch:nothing') {
  %called = ();
  ok check_acl($row, [$rule]), "checkAcl__rule_${rule}__matches_as_a_missing_property";
  is_deeply \%called, {}, "checkAcl__rule_${rule}__calls_no_method";
}

my $device = App::Netdisco::DB->connect('dbi:Pg:dbname=none', '', '')
  ->resultset('Device')->new_result({ ip => '192.0.2.1', vendor => 'cisco' });
ok  check_acl($device, ['vendor:cisco']), 'checkAcl__column_of_a_Device_row__matches';
ok !check_acl($device, ['in_storage:.*']), 'checkAcl__method_of_a_Device_row__does_not_match';

# with_properties loads columns of other tables into a port row, and a rule
# may name them (portctl_by_role, hide_deviceports, a custom field's no list)
my $ports = App::Netdisco::DB->connect('dbi:Pg:dbname=none', '', '')->source('DevicePort');
my $port = $ports->result_class->inflate_result($ports,
  { ip => '192.0.2.1', port => 'Gi1', vlan => 10, remote_is_phone => 1, ifindex => 7 });

ok  check_acl($port, ['remote_is_phone:1']), 'checkAcl__loaded_column_of_another_table__matches';
ok !check_acl($port, ['remote_is_phone:0']), 'checkAcl__loaded_column_with_another_value__does_not_match';
ok  check_acl($port, ['!remote_is_phone:0']), 'checkAcl__negated_rule_on_a_loaded_column__matches';
ok !check_acl($port, ['!remote_is_phone:1']), 'checkAcl__negated_rule_on_a_loaded_column_with_its_value__does_not_match';
ok  check_acl($port, ['ifindex:7']), 'checkAcl__loaded_ifindex__matches';
ok !check_acl($port, ['remote_is_wap:1']), 'checkAcl__column_that_was_not_loaded__does_not_match';
ok  check_acl($port, ['native:10']), 'checkAcl__native_of_a_port__matches_its_vlan';
ok !check_acl($port, ['native:99']), 'checkAcl__native_with_another_value__does_not_match';
ok  check_acl($port, ['!native:99']), 'checkAcl__negated_native_with_another_value__matches';
ok !check_acl($port, ['!native:10']), 'checkAcl__negated_native_with_its_value__does_not_match';
ok !check_acl($port, ['in_storage:.*', 'delete:.*', 'last_comment:.*']),
  'checkAcl__methods_of_a_port_row__do_not_match';

done_testing;
