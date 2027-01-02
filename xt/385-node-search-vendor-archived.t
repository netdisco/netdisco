#!/usr/bin/env perl

# Node search falls back to the vendor's name when nothing else matches and
# Vendor is ticked. That search left out the Archived option, so it listed
# archived addresses whether or not Archived was ticked.
#
# No database is needed: each search finds nothing, and its SQL is kept.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;

# after Dancer, which turns every warning on
no warnings qw/once redefine/;

my $schema = do {
  local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
  my $s = App::Netdisco::DB->clone;
  $s->storage_type('::DBI::Pg');
  $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
  $s;
};

my (%params, @searches);
*App::Netdisco::Web::Plugin::Search::Node::schema = sub { $schema };
*App::Netdisco::Web::Plugin::Search::Node::param = sub { $params{ $_[0] } };
*App::Netdisco::Web::Plugin::Search::Node::ipv4_from_hostname = sub { undef };
*App::Netdisco::DB::ResultSet::has_rows = sub { push @searches, ${ $_[0]->as_query }->[0]; 0 };

sub vendor_search {
  %params = (q => 'Apple', show_vendor => 'on', @_);
  @searches = ();
  App::Netdisco::Web::Plugin::Search::Node::_search_node();
  my ($sql) = grep { /manufacturer\.company ILIKE/i } @searches;
  return $sql // '';
}

like vendor_search(), qr/WHERE .*\bactive\b/s,
  'nodeSearch__vendor_without_archived__asks_for_active_addresses';
my $archived = vendor_search(archived => 'on');
like $archived, qr/WHERE /, 'nodeSearch__vendor_with_archived__searches';
unlike $archived, qr/WHERE .*\bactive\b/s,
  'nodeSearch__vendor_with_archived__asks_for_every_address';

done_testing;
