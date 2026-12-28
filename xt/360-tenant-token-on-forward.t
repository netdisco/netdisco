#!/usr/bin/env perl

use strict;
use warnings;

# A token is checked before a /t/<tenant>/ request is forwarded, with the
# default tenant's settings.
#
# The real hooks and tenant routes run. The session and the token lookup are
# faked; the lookup records the tenant it was called under.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;

BEGIN {
  require DBI;
  no warnings 'redefine';
  *DBI::connect = sub { die "this test must not open a database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer qw/:syntax :tests/;
use Dancer::Test;

config->{logger} = 'null';
setting('tenant_tags' => ['east']);

no warnings qw/once redefine/; # the glob overrides below are deliberate

my (%store, @checked_under, @ran_as);
{ package FakeSession; sub destroy { %store = () } }
{ package FakeUser; sub username { 'token-owner' } }
{ package NoRows; sub resultset { $_[0] } sub find { undef } sub create { $_[0] } }

*App::Netdisco::Web::AuthN::session = sub {
  return bless({}, 'FakeSession') unless @_;
  return $store{$_[0]} if @_ == 1;
  return ($store{$_[0]} = $_[1]);
};
*App::Netdisco::Web::AuthN::_session_is_current
  = sub { defined $store{logged_in_stamp} ? 1 : 0 };
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  push @checked_under, (vars->{'tenant'} // '(default)');
  return bless({}, 'FakeUser');
};

get '/ajax/test/whoami' => sub {
  push @ran_as, (App::Netdisco::Web::AuthN::session('logged_in_user') // '(nobody)');
  return 'ran';
};

sub request_with_token {
  my ($path, $params, %session) = @_;
  %store = %session;
  @checked_under = @ran_as = ();
  return dancer_response(GET => $path, {
    params  => ($params || {}),
    headers => [ Authorization => 'Apikey sometoken', Accept => 'application/json' ],
  });
}

my %own_session = (logged_in_user => 'someone', logged_in_stamp => 'x');

subtest 'before_hook__tenant_api_path__checks_token_under_default_tenant' => sub {
  # no such route, so 404 from the handler for unknown API paths means it got through
  my $res = request_with_token('/t/east/api/v1/nosuchroute');
  is $res->status, 404, 'the request gets past the token check';
  is_deeply \@checked_under, ['(default)'], 'the token was checked once, before the forward';
  is $store{logged_in_user}, 'token-owner', 'and the request carries the user of the token';
};

subtest 'before_hook__tenant_page_asked_as_api_with_session__does_not_check_token_under_tenant' => sub {
  my $res = request_with_token('/t/east/ajax/test/whoami',
    { return_url => '/t/east/api/x' }, %own_session);
  is $res->status, 401, 'the request is refused';
  is_deeply \@checked_under, [], 'the token was not checked with the tenant in place';
  is_deeply \@ran_as, [], 'and the route did not run';
};

subtest 'before_hook__tenant_page_asked_as_api_without_session__is_refused' => sub {
  my $res = request_with_token('/t/east/ajax/test/whoami', { return_url => '/t/east/api/x' });
  is $res->status, 401, 'the request is refused';
  is_deeply [ @checked_under, @ran_as ], [], 'nothing was checked and no route ran';
};

subtest 'before_hook__default_page_asked_as_api__checks_token_under_default_tenant' => sub {
  my $res = request_with_token('/ajax/test/whoami', { return_url => '/api/x' }, %own_session);
  is_deeply \@checked_under, ['(default)'], 'the token was checked without a tenant';
  is_deeply \@ran_as, ['token-owner'], 'and the route ran as the user of the token';
};

subtest 'before_hook__tenant_page_with_session_only__still_runs' => sub {
  %store = %own_session;
  @checked_under = @ran_as = ();
  my $res = dancer_response(GET => '/t/east/ajax/test/whoami');
  is_deeply \@checked_under, [], 'no token was checked';
  is_deeply \@ran_as, ['someone'], 'and the route ran as the user of the session';
};

subtest 'logout__tenant_path_with_current_session_and_token__does_not_check_token_under_tenant' => sub {
  local *App::Netdisco::Web::AuthN::schema = sub { return bless {}, 'NoRows' };
  my $res = request_with_token('/t/east/logout', { return_url => '/t/east/api/x' }, %own_session);
  is_deeply \@checked_under, [], 'the token was not checked with the tenant in place';
};

done_testing;
