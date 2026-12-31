#!/usr/bin/env perl

# portctl_no and portctl_only are matched on the stored device, so that rules on a
# tag, custom field or property apply. A port's custom field needs a role that
# covers the port. A rule on a custom field, location or contact is found in
# any setting.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing'; delete $ENV{ND2_DO_FORCE} }

use Test::More 0.88;
use App::Netdisco;
use Dancer qw/setting/;
use App::Netdisco::Util::Port qw/port_acl_check port_custom_field_check action_changes_acl/;

{ package FakeDevice;
  sub new { my ($c, %v) = @_; return bless { ip => '192.0.2.1', %v }, $c }
  sub ip { $_[0]->{ip} } sub in_storage { 1 } sub vendor { 'cisco' }
  sub tags { ['core'] } sub custom_fields { '{"site":"hq"}' }
}
{ package FakePort;
  sub new { my ($c, %v) = @_; return bless { ip => '192.0.2.1', %v }, $c }
  sub ip { $_[0]->{ip} } sub port { $_[0]->{port} }
}
{ package FakeUser;
  sub new { my ($c, %v) = @_; return bless { port_control => 1, %v }, $c }
  sub admin { $_[0]->{admin} } sub port_control { $_[0]->{port_control} }
  sub portctl_roles { $_[0]->{portctl_roles} }
}
{
  no warnings 'redefine';
  *App::Netdisco::Util::Port::get_device = sub { FakeDevice->new(ip => shift) };
  *App::Netdisco::Util::Port::get_port = sub {
    my ($device, $name) = @_;
    return if $name eq 'missing';
    return (FakeDevice->new(ip => $device), FakePort->new(port => $name));
  };
}

my $port = FakePort->new(port => 'Gi1');
foreach my $rule ('tag:core', 'cf:site:hq', 'vendor:cisco', '192.0.2.1', '192.0.2.0/24') {
  foreach my $device (FakeDevice->new, undef) {
    my $given = ($device ? 'a_device' : 'no_device');
    setting(portctl_no => [$rule]); setting(portctl_only => []);
    ok !port_acl_check($port, $device), "portAclCheck__portctl_no_${rule}_with_${given}__denies";
    setting(portctl_no => []); setting(portctl_only => [$rule]);
    ok port_acl_check($port, $device), "portAclCheck__portctl_only_${rule}_with_${given}__allows";
  }
}
setting(portctl_no => ['tag:edge']); setting(portctl_only => []);
ok port_acl_check($port, FakeDevice->new), 'portAclCheck__rule_for_another_tag__allows';

setting(portctl_by_role => { some => { '192.0.2.1' => 'port:Gi1' } });
my $limited = FakeUser->new(portctl_roles => ['some']);
ok  port_custom_field_check('192.0.2.1', 'Gi1', $limited), 'portCustomField__port_in_the_role__is_allowed';
ok !port_custom_field_check('192.0.2.1', 'Gi2', $limited), 'portCustomField__another_port__is_refused';
ok !port_custom_field_check('192.0.2.1', 'missing', $limited), 'portCustomField__unknown_port__is_refused';
ok  port_custom_field_check('192.0.2.1', 'Gi2', FakeUser->new), 'portCustomField__user_without_a_role__is_allowed';

my %rules_in = (
  skip_neighbors => ['location:lab.*', '!cf:owner:noc'],
  tags           => { device => { core => ['cf:owner:noc', 'location:dc1'] } },
  schedule       => { macsuck => { when => '1 * * * *', only => ['location:dc1', 'cf:owner:noc'] } },
  hooks          => [{ type => 'exec', event => 'discover',
                       filter => { only => ['location:dc1', 'cf:owner:noc'] } }],
);
# a rule may also read the column that holds every custom field
{
  my $before = setting('skip_neighbors');
  setting(skip_neighbors => ['custom_fields:.*"owner": ?"noc".*']);
  ok action_changes_acl('cf_owner'), 'actionChangesAcl__cf_with_a_rule_on_the_custom_fields_column__is_true';
  ok !action_changes_acl('location'), 'actionChangesAcl__location_with_a_rule_on_the_custom_fields_column__is_false';
  setting(skip_neighbors => $before);
}

# while a job runs, device_auth holds only the entries that suit its device
{
  local $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH
    = [{ tag => 'dc1', community => 'x', only => ['location:dc1'] }];
  ok action_changes_acl('location'), 'actionChangesAcl__rule_in_a_device_auth_entry_left_out_for_the_job__is_true';
  ok !action_changes_acl('contact'), 'actionChangesAcl__no_rule_in_device_auth_left_out_for_the_job__is_false';
}

foreach my $name (sort keys %rules_in) {
  my $before = setting($name);
  ok !action_changes_acl($_), "actionChangesAcl__${_}_with_no_rule_in_${name}__is_false"
    for qw/location cf_owner/;
  setting($name => $rules_in{$name});
  ok action_changes_acl($_), "actionChangesAcl__${_}_with_a_rule_in_${name}__is_true"
    for qw/location cf_owner/;
  ok !action_changes_acl($_), "actionChangesAcl__${_}_with_no_rule_in_${name}__stays_false"
    for qw/contact cf_owner2 portname/;
  setting($name => $before);
}

done_testing;
