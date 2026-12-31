#!/usr/bin/env perl

# The backend says at startup how to limit the addresses that discovery uses SNMP
# credentials for, when nothing limits them.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::DeviceAuth qw/fixup_device_auth open_credentials_warning/;
use Dancer qw/:script !pass/;
use File::Slurper qw/read_binary read_text/;
use YAML::XS ();

config->{logger} = 'null';
config->{host_groups} = { %{ setting('host_groups') }, mine => ['192.0.2.0/24'],
  loop => ['group:loop'] };

# the backend must not wait for DNS before it starts
my @lookups;
{
  no warnings 'redefine';
  *App::Netdisco::Util::Permission::hostname_from_ip = sub { push @lookups, $_[0]; return };
}

my %community = (tag => 'v2', community => 's3cret');

sub notice {
  my ($entries, %settings) = @_;
  local @{ config() }{ 'device_auth', keys %settings } = ($entries, values %settings);
  config->{device_auth} = [fixup_device_auth()];
  return open_credentials_warning();
}

my $text = notice([{%community}]);
like $text, qr/discover_only/, 'open_credentials_warning__as_shipped__names_discover_only';
like $text, qr/"only"/, 'open_credentials_warning__as_shipped__names_only';
like $text, qr/\(device_auth: v2\)/, 'open_credentials_warning__as_shipped__names_the_entry';
unlike $text, qr/s3cret/, 'open_credentials_warning__as_shipped__hides_the_credential';

my $limited = { %community, tag => 'limited', only => ['192.0.2.0/24'] };
like notice([$limited, {%community}]), qr/\(device_auth: v2\)/,
  'open_credentials_warning__one_of_two_limited__names_the_other';
like notice([{ community => 's3cret', read => 1 }]), qr/\(device_auth: number 1\)/,
  'open_credentials_warning__entry_without_tag__gives_its_number';

my @open = (
  ['snmpv3',            { tag => 'v3', user => 'u' }],
  ['only_is_any',       { %community, only => 'group:__ANY__' }],
  ['only_is_empty',     { %community, only => [] }],
  ['only_all_ipv4',     { %community, only => ['192.0.2.1', '0.0.0.0/0'] }],
  ['discover_only_any', {%community}, discover_only => ['group:__ANY__']],
  # one match is enough without op:and, so these let in all but one address
  ['only_mine_or_not_one',     { %community, only => ['192.0.2.0/24', '!192.0.2.9'] }],
  ['discover_only_mine_or_not_one', {%community}, discover_only => ['192.0.2.0/24', '!192.0.2.9']],
  ['only_not_one',             { %community, only => ['!192.0.2.9'] }],
  ['only_not_a_group',         { %community, only => ['!group:mine'] }],
  ['only_any_and_not_one',     { %community, only => ['op:and', 'group:__ANY__', '!192.0.2.9'] }],
  ['only_not_a_vendor',        { %community, only => ['!vendor:cisco'] }],
  ['only_not_a_host_name',     { %community, only => ['!core.example.com'] }],
  ['only_two_halves',          { %community, only => ['0.0.0.0/1', '128.0.0.0/1'] }],
  ['only_all_ipv6',            { %community, only => ['::/0'] }],
  # an IPv4 rule says nothing of IPv6 addresses, which a neighbor can report too
  ['no_all_ipv4_but_mine',     { %community, no => ['!192.0.2.0/24'] }],
  ['only_any_ipv6_and_not_one_ipv4', { %community, only => ['op:and', '::/0', '!192.0.2.9'] }],
  ['no_mine',                  { %community, no => ['192.0.2.0/24'] }],
  ['discover_no_mine',         {%community}, discover_no => ['192.0.2.0/24']],
  # lists of reserved ranges, which no neighbor uses
  ['discover_no_reserved',     {%community}, discover_no => ['240.0.0.0/4', '2001:2::/48', '10.99.0.0/16']],
  ['no_reserved',              { %community, no => ['224.0.0.0/3', '::/0'] }],
  ['no_most_reserved_ipv6',    { %community, no => ['0.0.0.0/0', '2001:2::/48'] }],
  ['only_zero_slash_zero',     { %community, only => ['0/0'] }],
  ['only_any',                 { %community, only => ['any'] }],
  ['only_default',             { %community, only => ['default'] }],
);
foreach my $case (@open) {
  my ($name, $entry, %settings) = @$case;
  ok notice([$entry], %settings), "open_credentials_warning__${name}__is_given";
}

my @quiet = (
  ['entry_limited',        $limited],
  ['entry_limited_by_group', { %community, only => 'group:mine' }],
  ['entry_any_and_mine',   { %community, only => ['op:and', 'group:__ANY__', '192.0.2.0/24'] }],
  ['no_any',               { %community, no => ['group:__ANY__'] }],
  ['no_all_but_mine',      { %community, no => ['!192.0.2.0/24', '!2001:db8::/32'] }],
  ['discover_no_any',      {%community}, discover_no => ['group:__ANY__']],
  ['discover_no_all_but_mine', {%community}, discover_no => ['!192.0.2.0/24', '!2001:db8::/32']],
  ['only_mine_v6_or_not_one_v4_and_no_v4', { %community, no => ['0.0.0.0/0'], only => ['2001:db8::/32', '!192.0.2.9'] }],
  ['only_lower_half',      { %community, only => ['0.0.0.0/1'] }],
  ['no_two_halves',        { %community, no => ['0.0.0.0/1', '128.0.0.0/1', '::/0'] }],
  ['no_any_word',          { %community, no => ['any', '::/0'] }],
  ['only_part_of_ipv6',    { %community, only => ['2001::/16'] }],
  ['only_range',           { %community, only => ['192.0.2.1-9'] }],
  ['only_vendor',          { %community, only => ['vendor:cisco'] }],
  ['only_host_name',       { %community, only => ['core.example.com', qr/example/] }],
  ['only_mine_and_not_one', { %community, only => ['op:and', '192.0.2.0/24', '!192.0.2.9'] }],
  ['only_group_in_a_loop', { %community, only => ['group:loop'] }],
  ['discover_only',        {%community}, discover_only => ['192.0.2.0/24']],
  ['discover_only_text',   {%community}, discover_only => '192.0.2.0/24'],
  ['no_neighbors',         {%community}, discover_neighbors => 0],
  ['neighbors_not_queued', {%community}, queue_neighbors => 0],
  ['not_for_reading',      { %community, read => 0, write => 1 }],
  ['ssh',                  { tag => 'ssh', driver => 'cli', platform => 'Linux' }],
);
foreach my $case (@quiet) {
  my ($name, $entry, %settings) = @$case;
  is notice([$entry], %settings), undef, "open_credentials_warning__${name}__is_silent";
}

is_deeply \@lookups, [], 'open_credentials_warning__any_rule__looks_up_no_name';

my $backend = read_text('bin/netdisco-backend-fg');
like $backend, qr/if \(my \$message = open_credentials_warning\(\)\) \{\s+warning \$message;/,
  'netdisco_backend__startup__logs_it_as_a_warning';

# the examples in the template are comments, so nothing else reads them
my $template = read_binary('share/environments/deployment.yml');
$template =~ s/^#(discover_only:\n)#(  - )/$1$2/m;
$template =~ s/^#(    only:)/$1/m;
my $config = YAML::XS::Load($template);
is_deeply $config->{discover_only}, ['192.0.2.0/24'],
  'deployment_yml__discover_only_uncommented__is_a_list';
is_deeply $config->{device_auth}->[0]->{only}, ['192.0.2.0/24'],
  'deployment_yml__only_uncommented__belongs_to_the_first_entry';

done_testing;
