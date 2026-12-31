#!/usr/bin/env perl

# Port search takes a number below 4096 as a VLAN and every other term as a
# port name, and the two branches build their own query. The VLAN branch never
# selected vlan_agg, so its VLANs column was blank (GitHub #1251), nor the
# connected device, and neither branch selected descr, so the CSV Description
# column was always empty. The CSV also wrote an empty Port cell for a device
# with no DNS or name, because Template Toolkit's `x = y IF z` sets x to an
# empty string when z is false rather than leaving it alone. Both branches now
# list a port's VLANs in order, as the Ports tab does, so rows in one table do
# not read "10, 99" and "99, 10".
#
# CI has no database, so the route runs against a schema that cannot connect.
# The query each branch builds is read before it would run, and canned rows
# stand in for what it returns.

use strict;
use warnings;
use utf8;

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';

    require DBI;
    no warnings 'redefine';
    *DBI::connect = sub { die "this test uses no database\n" };
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use Text::CSV ();

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer qw/:syntax :tests/;
use Dancer::Test;

setting('no_auth' => 1);
config->{logger} = 'null';

my $schema = do {
  local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
  my $s = App::Netdisco::DB->clone;
  $s->storage_type('::DBI::Pg');
  $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
  $s;
};

{
  no warnings qw/once redefine/;
  *App::Netdisco::Web::Plugin::Search::Port::schema = sub { $schema };
}

# Runs the route. The result set it builds is kept, and the canned rows are
# what its query returns.
sub search_port {
  my ($ajax, $rows, %params) = @_;
  my $built;
  no warnings 'redefine';
  local *DBIx::Class::ResultSet::all = sub { $built = shift; return @$rows };
  local $ENV{HTTP_X_REQUESTED_WITH} = ($ajax ? 'XMLHttpRequest' : undef);
  my $r = dancer_response(GET => '/ajax/content/search/port',
    { params => { partial => 'on', ethernet => 'on', %params } });
  return ($r, $built);
}

# What each row key is selected as. hri names the keys after `as`, and a key the
# query does not select reaches the templates and the API as nothing at all.
sub selected {
  my $rs = shift;
  my $attrs = $rs->_resolved_attrs;
  my %as;
  @as{ @{ $attrs->{as} } } = @{ $attrs->{select} };
  return \%as;
}

sub sql_of { return ${ shift->as_query }->[0] }

# Dancer::Test hands back the content as characters; Dancer encodes it as
# UTF-8 only on the way out to the client.
sub csv_lines {
  my $content = shift;
  my $parser = Text::CSV->new({ binary => 1 });
  return [ map { $parser->parse($_) or die $parser->error_diag; [ $parser->fields ] }
           grep { length } split /\r?\n/, $content ];
}

# every key the HTML table and the CSV read from a row
my @TABLE_KEYS = qw/up name ip vlan_agg speed properties.remote_dns lastchange_stamp/;
my @CSV_KEYS   = qw/name ip port descr vlan_agg device.dns device.name/;

my %BRANCH = (vlan => 10, name => 'Gi1/0/1');

foreach my $branch (sort keys %BRANCH) {
  subtest "portSearch__${branch}_branch__selects_every_key_the_views_read" => sub {
    my (undef, $rs) = search_port(1, [], q => $BRANCH{$branch});
    ok $rs, 'the route built a query' or return;
    my $as = selected($rs);
    ok exists $as->{$_}, "selects $_" for @TABLE_KEYS, @CSV_KEYS;
    like $as->{vlan_agg}, qr/ORDER BY/, 'the VLANs are listed in order';
  };
}

subtest 'portSearch__vlan_branch__lists_every_vlan_on_the_port' => sub {
  my (undef, $rs) = search_port(1, [], q => 10);
  my $as = selected($rs);
  my $sql = sql_of($rs);
  like $as->{vlan_agg}, qr/array_agg\(port_vlans_2\.vlan\b/,
    'VLANs come from a second join, not the one the search filters';
  like $sql, qr/\bport_vlans\.vlan = \?/, 'the search still filters on the VLAN';
  is scalar(() = $sql =~ m/JOIN device_port_vlan /g), 2,
    'device_port_vlan is joined once to filter and once to list';
  like $sql, qr/GROUP BY .*\bme\.descr\b/s, 'one row per port';
  # the API returns these rows as they are; this key was there before
  ok exists $as->{'port_vlans.vlan'}, 'still selects port_vlans.vlan for API clients';
};

my @ROWS = (
  { ip => '192.0.2.1', port => 'Gi1/0/2', name => 'ap trunk', descr => 'GigabitEthernet1/0/2',
    up => 'up', speed => '1 Gbps', vlan_agg => '10, 20, 30', lastchange_stamp => '',
    device => { dns => 'sw1.example.com', name => 'sw1' },
    properties => { remote_dns => 'ap1.example.com' } },
  { ip => '192.0.2.2', port => 'Fa0/1', name => 'desk', descr => 'Ethernet Café',
    up => 'up', speed => '100 Mbps', vlan_agg => '10', lastchange_stamp => '',
    device => { dns => undef, name => undef }, properties => { remote_dns => undef } },
  { ip => '192.0.2.3', port => 'Fa0/9', name => 'printer', descr => '=1+2',
    up => 'up', speed => '100 Mbps', vlan_agg => '10', lastchange_stamp => '',
    device => { dns => undef, name => 'sw3' }, properties => { remote_dns => undef } },
);

subtest 'portSearchCsv__rows__write_port_description_and_vlans' => sub {
  my ($r) = search_port(0, [ map {{ %$_ }} @ROWS ], q => 10);
  is $r->status, 200, 'answers';
  my $lines = csv_lines($r->content);
  is_deeply $lines->[0], [qw/Name Port Description VLANs/], 'header';
  is_deeply $lines->[1],
    ['ap trunk', '192.0.2.1 [ Gi1/0/2 ] (sw1.example.com)', 'GigabitEthernet1/0/2', '10, 20, 30'],
    'a port on a named device';
  is_deeply $lines->[2], ['desk', '192.0.2.2 [ Fa0/1 ]', 'Ethernet Café', '10'],
    'a device with no DNS or name still gets its port, and the description keeps its accent';
  is_deeply $lines->[3], ['printer', '192.0.2.3 [ Fa0/9 ] (sw3)', q{'=1+2}, '10'],
    'falls back to the device name, and a formula in the description stays neutralized';
  is scalar(@$lines), 4, 'one line per row';
};

done_testing;
