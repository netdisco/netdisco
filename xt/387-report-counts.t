#!/usr/bin/env perl

# Three reports counted joined rows, or a column that can be NULL, instead of
# the things they name:
# - a node has one row for each VLAN it is seen on, so a phone on the voice and
#   the data VLAN was two nodes on its port, and its one address was two
# - archived nodes join to their archived addresses, and were listed as having
#   several active ones
# - count() skips NULL, so devices that report no OS version were counted as 0
#
# CI has no database, so each report's query is read before it would run.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer ':tests';
use Dancer::Test;

setting('no_auth' => 1);
config->{logger} = 'null';
no warnings qw/once redefine/; # Dancer turned them on again

my $schema = do {
  local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
  my $s = App::Netdisco::DB->clone;
  $s->storage_type('::DBI::Pg');
  $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
  $s;
};
foreach my $plugin (qw/NodeMultiIPs PortMultiNodes InventoryByModelByOS/) {
  no strict 'refs';
  *{"App::Netdisco::Web::Plugin::Report::${plugin}::schema"} = sub { $schema };
  *{"App::Netdisco::Web::Plugin::Report::${plugin}::template"} = sub { '' };
}

my $sql;
*DBIx::Class::ResultSet::all = sub { $sql = ${ $_[0]->as_query }->[0]; return () };
sub query_of { $sql = ''; dancer_response(GET => "/ajax/content/report/$_[0]"); return $sql }

my $ips = query_of('nodemultiips');
like $ips, qr/WHERE \(? ?me\.active\b/, 'nodeMultiIps__archived_nodes__are_left_out';
like $ips, qr/SELECT .*COUNT\( DISTINCT\( ips\.ip \) \).* FROM node me/s,
  'nodeMultiIps__node_on_two_vlans__shows_each_address_once';
like $ips, qr/HAVING count\(DISTINCT ips\.ip\) > \?/,
  'nodeMultiIps__node_on_two_vlans_with_one_address__is_not_listed';

my $nodes = query_of('portmultinodes');
like $nodes, qr/SELECT .*COUNT\( DISTINCT\( nodes\.mac \) \).* FROM device me/s,
  'portMultiNodes__node_on_two_vlans__is_counted_once';
like $nodes, qr/HAVING count\(DISTINCT nodes\.mac\) > \?/,
  'portMultiNodes__port_with_one_node_on_two_vlans__is_not_listed';

like query_of('inventorybymodelbyos'), qr/SELECT .*COUNT\( ip \).* FROM device me/s,
  'inventoryByModelByOs__devices_without_os_version__are_counted';

done_testing;
