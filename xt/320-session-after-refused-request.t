#!/usr/bin/env perl

# Each request gets the session of its own cookie, also after a request that was
# refused before it reached a route.

use strict;
use warnings;

use File::Spec::Functions qw/catdir catfile updir/;
use FindBin;

BEGIN {
  $ENV{DANCER_PUBLIC} ||= catdir($FindBin::Bin, updir(), 'share', 'public');
  $ENV{DANCER_ENVDIR} = '/dev/null';
  $ENV{HARNESS_ACTIVE} = 1;
}

# the web app loads without a database, and must not find a real one here
use DBI;
BEGIN { no warnings 'redefine'; *DBI::connect = sub { die "no database in this test\n" }; }

use Test::More 0.88;
use HTTP::Request::Common;
use Plack::Test;
use Plack::Util;
use Session::Storage::Secure;

my $psgi = catfile($FindBin::Bin, updir(), 'bin', 'netdisco-web-fg');
my $app  = eval { Plack::Util::load_psgi($psgi) };
BAIL_OUT("could not load $psgi: $@") unless $app;
Dancer::Config::setting(logger => 'null');

{
  no warnings qw/redefine once/;
  *App::Netdisco::Web::AuthN::credential_stamp = sub { return 'stamp' };
}

my $store = Session::Storage::Secure->new(
  secret_key => Dancer::Config::setting('session_cookie_key'));

my $user;
Dancer::hook(before => sub { $user = Dancer::session('logged_in_user') });

test_psgi $app, sub {
  my $server = shift;

  my $user_of = sub {
    my $name = shift;
    my $cookie = $store->encode({ id => $name, logged_in_user => $name,
      logged_in_user_realm => 'users', logged_in_stamp => 'stamp' });
    undef $user;
    $server->(GET '/', Cookie => "dancer.session=$cookie");
    return $user;
  };

  is $user_of->('alice'), 'alice', 'session__first_request__is_that_of_its_cookie';

  foreach my $path ('/api/v1/queue/status', '/t/other/api/v1/queue/status') {
    is $server->(GET $path, Accept => 'application/json')->code, 401,
      "apiRequest__${path}_without_a_token__is_refused";
    is $user_of->('alice'), 'alice',
      "session__after_a_refused_request_to_${path}__is_that_of_its_cookie";
  }

  is $user_of->('bob'), 'bob', 'session__another_user__is_that_of_its_cookie';
};

done_testing;
