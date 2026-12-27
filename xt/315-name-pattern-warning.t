#!/usr/bin/env perl

# The backend warns when rules use the DNS name of a device and dns.no keeps names
# from being looked up.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::StartupWarnings 'name_pattern_warning';
use Dancer qw/:script !pass/;
use File::Slurper 'read_text';

config->{logger} = 'null';
my $shipped = setting('dns')->{no};
my $pattern = qr/^core-/;

sub warning_with {
  my ($dns_no, %settings) = @_;
  my %groups = (names => [$pattern], nested => ['group:names'], loop => ['group:loop'], net => ['192.0.2.0/24']);
  local @{ config() }{ 'dns', 'host_groups', keys %settings }
    = ({ %{ setting('dns') }, no => $dns_no }, { %{ setting('host_groups') }, %groups }, values %settings);
  return name_pattern_warning();
}

my $NET = ['10.0.0.0/8'];
like warning_with($NET, portctl_no => [$pattern]), qr/dns.*portctl_no/s,
  'name_pattern_warning__pattern_in_portctl_no__names_the_setting';
like warning_with($NET, portctl_no => [$pattern], discover_no => [$pattern]), qr/discover_no, portctl_no/,
  'name_pattern_warning__two_settings__names_both';
like warning_with($NET, device_auth => [{ tag => 'x', community => 's3cret', no => [$pattern] }]), qr/device_auth/,
  'name_pattern_warning__pattern_in_device_auth_no__names_it';
unlike warning_with($NET, device_auth => [{ tag => 'x', community => 's3cret', no => [$pattern] }]), qr/s3cret/,
  'name_pattern_warning__pattern_in_device_auth_no__hides_the_credential';

my @given = (
  ['one_pattern_as_value', $NET, portctl_no => $pattern],
  ['group_with_pattern',   $NET, portctl_no => ['group:nested']],
  ['dns_property',         $NET, portctl_no => ['dns:core-.*']],
  ['not_group_in_only',    $NET, portctl_only => ['!group:names']],
  ['not_dns_property_in_only', $NET, discover_only => ['!dns:core-.*']],
  ['not_group_in_device_auth_only', $NET, device_auth => [{ only => ['!group:names'] }]],
  ['not_group_in_role',    $NET, portctl_by_role => { ops => ['op:and', '10.0.0.0/8', '!group:names'] }],
  ['not_group_as_role',    $NET, portctl_by_role => { ops => '!group:names' }],
  ['not_group_in_role_with_ports', $NET, portctl_by_role => { ops => { '!group:names' => 'port:1' } }],
  ['dns_no_as_text',       '10.0.0.0/8', macsuck_no => [$pattern]],
  ['shipped_and_more',     [@$shipped, '10.0.0.0/8'], arpnip_no => [$pattern]],
);
my @silent = (
  ['as_shipped',           $shipped],
  ['shipped_dns_no',       $shipped, portctl_no => [$pattern]],
  ['link_local_as_in_the_wiki', ['fe80::/10', '169.254.0.0/16'], portctl_no => [$pattern]],
  ['link_local_as_once_shipped', ['fe80::/64', '169.254.0.0/16'], portctl_no => [$pattern]],
  ['empty_dns_no',         [], portctl_no => [$pattern]],
  ['undefined_dns_no',     undef, portctl_no => [$pattern]],
  ['no_pattern',           $NET, portctl_no => ['192.0.2.1', 'group:net', 'vendor:cisco', 'group:loop']],
  # not matching refuses the device here
  ['pattern_in_only',      $NET, portctl_only => [$pattern, 'group:names', 'dns:core-.*']],
  ['not_group_in_no',      $NET, portctl_no => ['!group:names']],
  ['group_in_role',        $NET, portctl_by_role => { ops => ['group:names'], other => { 'group:names' => 'port:1' } }],
  ['no_roles',             $NET, portctl_by_role => []],
  ['role_without_rules',   $NET, portctl_by_role => { ops => undef }],
);
ok defined warning_with(@$_[1 .. $#$_]), "name_pattern_warning__$_->[0]__is_given" for @given;
is warning_with(@$_[1 .. $#$_]), undef, "name_pattern_warning__$_->[0]__is_silent" for @silent;

like read_text('bin/netdisco-backend-fg'), qr/warning \$_ for .*name_pattern_warning\(\)/,
  'netdisco_backend__startup__logs_the_warning';

done_testing;
