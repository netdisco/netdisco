#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;

# App::Netdisco::Web trims the search term `q` in a before hook, so it runs for
# every request that carries one, on any route. The trim has to cost no more
# than one pass over the value: a single pattern covering both ends rescans
# each inner run of whitespace once per character in it.
#
# The probe route is registered here, under /ajax/ and with no_auth, for the
# reasons given in xt/61-admin-sidebar-key.t.
#
# The app copes without a database, and the trim needs none, so the connect is
# refused here and a local database plays no part in the result.

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';

    require DBI;
    no warnings 'redefine';
    *DBI::connect = sub { die "this test uses no database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
use Dancer qw/:syntax :tests/;
use Dancer::Test;
use Dancer::Plugin::Ajax;

setting('no_auth' => 1);

my $trimmed;
ajax '/ajax/content/xtsearchtermprobe' => sub {
    $trimmed = param('q');
    return 'probed';
};

sub trim_by_request {
    my %params = @_;
    local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
    undef $trimmed;
    my $r = dancer_response(GET => '/ajax/content/xtsearchtermprobe',
                            { params => \%params });
    is $r->content, 'probed', 'the request reached the route';
    return $trimmed;
}

subtest 'search_term__whitespace_at_the_ends__is_trimmed' => sub {
    is trim_by_request(q => '  sw1'), 'sw1', 'leading';
    is trim_by_request(q => 'sw1  '), 'sw1', 'trailing';
    is trim_by_request(q => "\t sw1 \r\n"), 'sw1', 'both, of mixed kinds';
    is trim_by_request(q => "\x{3000}sw\x{e9}1\x{3000}"), "sw\x{e9}1", 'Unicode';
    is trim_by_request(q => " \t "), '', 'nothing but whitespace';
};

subtest 'search_term__whitespace_inside__is_kept' => sub {
    is trim_by_request(q => ' core  switch '), 'core  switch', 'spaces';
    is trim_by_request(q => " one \n two\n"), "one \n two", 'a newline';
};

subtest 'search_term__nothing_to_trim__is_unchanged' => sub {
    is trim_by_request(q => 'sw1'), 'sw1', 'a plain term';
    is trim_by_request(q => '0'), '0', 'zero';
    is trim_by_request(q => ''), '', 'an empty term';
    is trim_by_request(), undef, 'no term at all';
    is_deeply trim_by_request(q => ['sw1', 'sw2']), ['sw1', 'sw2'],
      'a repeated parameter';
};

# One pass over these takes a few milliseconds. Rescanning a run of this length
# for each of its characters is tens of billions of steps, so the limit leaves
# room for a slow machine without letting that through.
subtest 'search_term__long_run_of_whitespace__is_trimmed_in_one_pass' => sub {
    my $run   = ' ' x 300_000;
    my $limit = 2;

    my %terms = (
        'inside'             => [ "a${run}a",          "a${run}a" ],
        'inside, wide chars' => [ "\x{100}${run}a",    "\x{100}${run}a" ],
        'at the ends'        => [ "${run}a${run}",     'a' ],
        'everywhere'         => [ "${run}a${run}a${run}", "a${run}a" ],
    );

    foreach my $where (sort keys %terms) {
        my ($term, $expected) = @{ $terms{$where} };

        my $started = (times)[0];
        my $got     = trim_by_request(q => $term);
        my $spent   = (times)[0] - $started;

        # not is(), which would print the whole term on a failure
        ok $got eq $expected, "$where: trimmed correctly";
        note "$where: $spent CPU seconds";
        cmp_ok $spent, '<', $limit, "$where: CPU seconds spent"
          or last; # the other terms would take as long to fail
    }
};

done_testing;
