#!/usr/bin/env perl

# The SNMP tab and each of its routes need the admin role, as downloading a snapshot
# does.

use strict;
use warnings;
no warnings 'redefine';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; $ENV{HARNESS_ACTIVE} = 1 }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use Dancer::Test;
no warnings 'redefine';

config->{logger} = 'null';
my ($is_admin, $reached);
*App::Netdisco::Web::AuthN::credential_stamp = sub { return 'unchanged' };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles = sub {
  my @roles = ('port_control', 'api', ($is_admin ? 'admin' : ()));
  return wantarray ? @roles : \@roles;
};
*App::Netdisco::Web::Plugin::Device::SNMP::schema = sub { $reached++; die "reached the database\n" };

my ($tab) = grep { $_->{tag} eq 'snmp' } @{ setting('_device_tabs') };
ok $tab, 'snmp_tab__shipped_config__is_registered';

session logged_in_user => 'someone';
$is_admin = 0;
ok !$tab->{render_if}->(undef), 'snmp_tab__other_user__is_not_shown';
$is_admin = 1;
ok $tab->{render_if}->(undef), 'snmp_tab__admin__is_shown';

my $source = do { open my $fh, '<', $INC{'App/Netdisco/Web/Plugin/Device/SNMP.pm'} or die $!; local $/; <$fh> };
my @routes = ($source =~ m/^(?:get|post|any|ajax)\s+.*$/mg);
cmp_ok scalar @routes, '>=', 5, 'snmp_routes__source__are_found';
like $_, qr/=> require_role admin => sub \{$/, 'snmp_route__needs_admin__' . (m/'([^']+)'/)[0] for @routes;

my %request = (
  tab       => ['/ajax/content/device/snmp', { q => '192.0.2.1' }],
  tree      => ['/ajax/content/device/192.0.2.1/snmptree/.1', {}],
  search    => ['/ajax/content/device/192.0.2.1/snmpsearch', { term => 'sysName' }],
  typeahead => ['/ajax/data/snmp/typeahead', { term => 'sysName' }],
  node      => ['/ajax/content/device/192.0.2.1/snmpnode/.1.3', {}],
);
# a login by header, as in xt/273
set trust_x_remote_user => 1;
$ENV{REMOTE_ADDR} = '127.0.0.1';
$ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';

sub response_for {
  my ($path, $params) = @_;
  Dancer::Cookies->init;
  return dancer_response(GET => $path, { headers => ['X-REMOTE_USER' => 'someone'], params => $params });
}

foreach my $name (sort keys %request) {
  my ($path, $params) = @{ $request{$name} };
  $is_admin = 0; $reached = 0;
  my $response = response_for($path, $params);
  is $reached, 0, "snmp_${name}__other_user__does_not_reach_the_data";
  isnt $response->status, 200, "snmp_${name}__other_user__is_refused";

  $is_admin = 1; $reached = 0;
  response_for($path, $params);
  ok $reached, "snmp_${name}__admin__reaches_the_data";
}

done_testing;
