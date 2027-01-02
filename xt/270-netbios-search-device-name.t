#!/usr/bin/env perl

# Node search draws every "Node on Port" row with the switch's address, its own
# name and the port's name. Found by NetBIOS name, the switch's own name was
# left empty, because that search reads the sightings through NodeNbt, which did
# not fetch it, and every other search reads them through NodeIp or Node.
#
# The same node is found both ways here and has to be drawn the same. The rows
# come from an in-memory SQLite database, so no Netdisco database is needed.

use strict;
use warnings;

use Test::More 0.88;
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';
use App::Netdisco::DB;

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

# this database is not deployed by netdisco-db-deploy
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /currently unversioned/ };

my $db = App::Netdisco::DB->connect('dbi:SQLite:dbname=:memory:');
my $dbh = $db->storage->dbh;
$dbh->sqlite_create_function('to_char', 2, sub { $_[0] });
foreach my $class (qw/Device DevicePort Node NodeIp NodeNbt NodeWireless/) {
  my $source = $db->source($class);
  $dbh->do(sprintf 'CREATE TABLE %s (%s)', $source->name,
    join ', ', map {"$_ text"} $source->columns);
}

my $mac = '00:00:5e:00:53:01';
$db->resultset('Device')->create({
  ip => '192.0.2.10', dns => 'sw1.example.com', name => 'XT270-Access-1' });
$db->resultset('DevicePort')->create({
  ip => '192.0.2.10', port => 'Gi1/0/1', name => 'Desk 4' });
$db->resultset('Node')->create({
  mac => $mac, switch => '192.0.2.10', port => 'Gi1/0/1', vlan => 10, active => 1 });
$db->resultset('NodeIp')->create({ mac => $mac, ip => '192.0.2.50', vrf => '', active => 1 });
$db->resultset('NodeNbt')->create({
  mac => $mac, ip => '192.0.2.50', nbname => 'XT270-PC', domain => 'XT270', active => 1 });

sub sighting {
  my ($found) = @_;
  my ($html, $error) = render_template('ajax/search/node_by_ip.tt', {
    macs => $found, archive_filter => { -bool => 'active' },
    mac_format_call => 'as_ieee', params => {}, settings => {},
    device_ports => '/device?tab=ports', search_node => '/search?tab=node',
  });
  is $error, undef, 'renders';
  my ($cell) = ($html // '') =~ m{<td>Node on Port</td>\s*<td[^>]*>(.*?)</td>}s;
  return ($cell // '') =~ s/\s+/ /gr;
}

# the router columns are what with_router adds, which needs PostgreSQL
my $by_ip = sighting(scalar $db->resultset('NodeIp')->search({}, {
  '+select' => [\'NULL', \'NULL'], '+as' => [qw/router_ip router_name/] }));
my $by_netbios = sighting(scalar $db->resultset('NodeNbt')->search({}));

like $by_ip, qr/\(192\.0\.2\.10 - XT270-Access-1 - &quot;Desk 4&quot;\)/,
  'node_search__found_by_ip__names_the_switch';
like $by_netbios, qr/\(192\.0\.2\.10 - XT270-Access-1 - &quot;Desk 4&quot;\)/,
  'node_search__found_by_netbios_name__names_the_switch';
is $by_netbios, $by_ip,
  'node_search__found_either_way__draws_the_same_sighting';

done_testing;
