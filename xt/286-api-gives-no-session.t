#!/usr/bin/env perl

# An API token is checked on every call, so the answer carries no web session.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use HTTP::Request;
use HTTP::Message::PSGI;
use Plack::Util;

{ package FakeUser;
  sub username { 'someone' } sub fullname { '' } sub admin { 1 }
  sub port_control { 1 } sub portctl_roles { [] } sub in_storage { 1 }
}
{
  no warnings qw/redefine once/;
  my $user = bless {}, 'FakeUser';
  *App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token
    = sub { return ($_[1] eq 'goodtoken' ? $user : undef) };
  *App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return $user };
  *Dancer::Plugin::Auth::Extensible::user_roles
    = sub { return wantarray ? qw/api api_admin/ : [qw/api api_admin/] };
  *App::Netdisco::Web::API::Queue::jq_insert = sub { return 1 };
  # as with a database, where the session is checked again after a forward
  *App::Netdisco::Web::AuthN::credential_stamp = sub { return 'stamp' };
}

# search and report API routes forward to an /ajax/ route
get '/api/v1/search/xt'          => sub { forward '/ajax/content/search/xt' };
get '/ajax/content/search/xt'    => sub { return 'the answer for '. session('logged_in_user') };
my $routes = Dancer::App->current->registry->routes->{'get'};
unshift @$routes, splice(@$routes, -2); # ahead of the not-found route

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';

sub answer {
  my $env = HTTP::Request->new(@_)->to_psgi;
  $env->{REMOTE_ADDR} = '127.0.0.1';
  my ($status, $headers) = @{ $app->($env) };
  my @cookies = map  { $headers->[ $_ + 1 ] }
                grep { $_ % 2 == 0 and lc $headers->[$_] eq 'set-cookie' } 0 .. $#$headers;
  our $body = join '', @{ $app->($env)->[2] || [] };
  return ($status, scalar grep { m/^dancer|session/i } @cookies);
}

my ($status, $cookies) = answer(POST => '/api/v1/queue/jobs',
  [ Authorization => 'goodtoken', Accept => 'application/json' ], '[]');
is $status, 200, 'apiCall__good_token__is_answered';
is $cookies, 0, 'apiCall__good_token__sets_no_session_cookie';

foreach my $case (
  ['forwarded_route',        '/api/v1/search/xt?q=a',             [ Authorization => 'goodtoken' ]],
  ['tenant_route',           '/t/netdisco/api/v1/search/xt?q=a',  [ Authorization => 'goodtoken' ]],
) {
  my ($what, $path, $headers) = @$case;
  ($status, $cookies) = answer(GET => $path, $headers);
  is $status, 200, "apiCall__${what}__is_answered";
  is our $body, 'the answer for someone', "apiCall__${what}__reaches_the_route";
  is $cookies, 0, "apiCall__${what}__sets_no_session_cookie";
}
is +(answer(GET => '/t/netdisco/api/v1/search/xt', [ Authorization => 'bad' ]))[0], 401,
  'apiCall__tenant_route_with_a_bad_token__is_refused';
is +(answer(GET => '/t/netdisco/api/v1/search/xt', []))[0], 401,
  'apiCall__tenant_route_with_no_token__is_refused';

($status, $cookies) = answer(GET => '/login', []);
is $status, 200, 'loginPage__is_answered';
is $cookies, 1, 'loginPage__still_sets_a_session_cookie';

done_testing;
