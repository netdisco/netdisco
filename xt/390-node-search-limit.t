#!/usr/bin/env perl

# A node search for a large prefix, or for "a*", drew every match, with about
# five queries for each. At 10,000 matches the template gave up, after 50,000
# queries, and the search failed. The API went through the template too.
#
# The page now draws the first 1000 and says so. The API draws no page, sends
# up to 10,000 of each kind, and answers 400 when there are more.
#
# With a LIMIT, PostgreSQL compared the router of each address with every device,
# and ran out of memory, until the join could use the key of the device table.
#
# The search is for a NetBIOS name, and the names are in an in-memory SQLite
# database, so no Netdisco database is needed.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Scalar::Util 'refaddr';
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer 'from_json';

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

# after Dancer, which turns every warning on
no warnings qw/once redefine/;

# this database is not deployed by netdisco-db-deploy
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /currently unversioned/ };

my $db = App::Netdisco::DB->connect('dbi:SQLite:dbname=:memory:');
$db->storage->dbh->do('CREATE TABLE node_nbt ('
  . join(', ', map {"$_ text"} $db->source('NodeNbt')->columns) . ')');
$db->resultset('NodeNbt')->populate([ map {{
  mac => sprintf('00:00:5e:00:%02x:%02x', $_ / 256, $_ % 256), nbname => "PC$_" }} 1 .. 10_001 ]);

my ($found, $is_api, $drawn);
*App::Netdisco::DB::ResultSet::NodeNbt::search_by_name = sub { $found };
*App::Netdisco::DB::ResultSet::has_rows = sub { refaddr $_[0] == refaddr $found };
*App::Netdisco::Web::Plugin::Search::Node::schema = sub { $db };
*App::Netdisco::Web::Plugin::Search::Node::param = sub { $_[0] eq 'q' ? 'PC*' : undef };
*App::Netdisco::Web::Plugin::Search::Node::request_is_api_search = sub { $is_api };
*App::Netdisco::Web::Plugin::Search::Node::send_error = sub { die "$_[1] $_[0]\n" };
*App::Netdisco::Web::Plugin::Search::Node::template = sub {
  my ($view, $tokens) = @_;
  while (my $row = $tokens->{macs}->next) { $drawn++ }
  return '<table>';
};

# a search that finds this many names
sub search {
  my ($matches, $api) = @_;
  $found = $db->resultset('NodeNbt')->search_rs(\[ 'me.rowid <= ?', $matches ]);
  ($is_api, $drawn) = ($api, 0);
  return eval { App::Netdisco::Web::Plugin::Search::Node::_search_node() } // $@;
}

like search(1001), qr/^<div class="alert alert-info">Showing the first 1000 of .*<table>$/,
  'nodeSearch__more_matches_than_the_limit__says_so';
is $drawn, 1000, 'nodeSearch__more_matches_than_the_limit__draws_the_limit';

is search(1000), '<table>', 'nodeSearch__as_many_as_the_limit__says_nothing';
is $drawn, 1000, 'nodeSearch__as_many_as_the_limit__draws_them_all';

my $sent = eval { from_json(search(10_000, 'api')) } || {};
is_deeply [ map {"$_ " . scalar @{ $sent->{$_} }} keys %$sent ], ['macs 10000'],
  'nodeSearchApi__as_many_as_its_limit__sends_them_all';
is $drawn, 0, 'nodeSearchApi__any_search__draws_no_page';

is search(10_001, 'api'), "400 More than 10000 matches, search for something narrower\n",
  'nodeSearchApi__more_matches_than_its_limit__is_refused';

like ${ $db->resultset('NodeIp')->with_router->as_query }->[0],
  qr/ON router\.ip = \(SELECT .+\)::inet/, 'nodeSearch__router_of_an_address__is_joined_by_key';

done_testing;
