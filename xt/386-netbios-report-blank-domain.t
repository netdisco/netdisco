#!/usr/bin/env perl

# The NetBIOS Inventory sidebar sends "blank" for the blank domain, which is
# stored as an empty string. The report looked for the word "blank" when other
# domains were chosen with it, so its nodes were missing from the table and the
# CSV.
#
# The rows come from an in-memory SQLite database, so no Netdisco database is
# needed.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer ':tests';
use Dancer::Test;

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

setting('no_auth' => 1);
config->{logger} = 'null';
no warnings qw/once redefine/; # Dancer turned them on again

# this database is not deployed by netdisco-db-deploy
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /currently unversioned/ };

my $db = App::Netdisco::DB->connect('dbi:SQLite:dbname=:memory:');
*App::Netdisco::Web::Plugin::Report::Netbios::schema = sub { $db };
$db->storage->dbh->do('CREATE TABLE node_nbt ('
  . join(', ', map {"$_ text"} $db->source('NodeNbt')->columns) . ')');
my $last = 0;
$db->resultset('NodeNbt')->create({
  mac => '00:00:5e:00:53:0'. ++$last, nbname => $_->[0], domain => $_->[1],
  time_first => '2026-01-01 00:00:00', time_last => '2026-01-01 00:00:00' })
    for ['PC-NONE', ''], ['PC-SALES', 'SALES'], ['PC-LAB', 'LAB'];

sub in_table {
  my $res = dancer_response(GET => '/ajax/content/report/netbios/data',
    { params => { draw => 1, domain => $_[0] } });
  return [ sort map { $_->{nbname} } @{ from_json($res->content)->{data} } ];
}
sub in_csv {
  my $res = dancer_response(GET => '/ajax/content/report/netbios', { params => { domain => $_[0] } });
  return [ sort $res->content =~ m/(PC-\w+)/g ];
}

foreach my $case (
  [ 'blank',              ['PC-NONE'],             'blank_domain' ],
  [ 'SALES',              ['PC-SALES'],            'named_domain' ],
  [ ['blank', 'SALES'],   ['PC-NONE', 'PC-SALES'], 'blank_and_named_domain' ],
  [ ['LAB', 'SALES'],     ['PC-LAB', 'PC-SALES'],  'two_named_domains' ],
) {
  my ($domain, $nodes, $name) = @$case;
  is_deeply in_table($domain), $nodes, "netbios__${name}__lists_its_nodes";
  is_deeply in_csv($domain), $nodes, "netbiosCsv__${name}__lists_its_nodes";
}

done_testing;
