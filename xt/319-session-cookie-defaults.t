#!/usr/bin/env perl

# The shipped defaults for the session cookie and the framing headers.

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

sub setting { return Dancer::Config::setting(@_) }

# a page that stores something in the session, under a path open to all, and
# ahead of the not-found route
Dancer::get('/login' => sub {
  my $before = Dancer::session('xt319');
  Dancer::session(xt319 => 'stored');
  return 'before: '. ($before || 'nothing');
});
my $routes = Dancer::App->current->registry->routes->{'get'};
unshift @$routes, pop @$routes;

my ($cookie, $response);
sub fetch {
  my @headers = @_;
  test_psgi $app, sub {
    $response = shift->(GET 'http://netdisco.example.com/login', @headers);
  };
  ($cookie) = grep { /^dancer\.session=/ } $response->header('Set-Cookie');
  $cookie = '' unless defined $cookie;
  return $cookie;
}

# salt~expires~data~mac~version
sub server_limit {
  my ($value) = $cookie =~ m/^dancer\.session=([^;]*)/;
  $value =~ s/%7E/~/gi;
  my $expires = (split m/~/, $value)[1];
  return ($expires ? $expires - time : undef);
}

my @https = ('X-Forwarded-Proto' => 'https');

is setting('session_secure'), 'auto', 'sessionSecure__shipped__is_auto';

like fetch(), qr/^dancer\.session=./, 'sessionCookie__stored_value__is_sent';
is $response->content, 'before: nothing', 'sessionCookie__none__has_no_value';
unlike $cookie, qr/;\s*secure/i, 'sessionSecure__auto_over_http__is_not_secure';
like fetch(@https), qr/;\s*secure/i, 'sessionSecure__auto_over_https__is_secure';

setting(session_secure => 1);
like fetch(), qr/;\s*secure/i, 'sessionSecure__true_over_http__is_secure';
setting(session_secure => 0);
unlike fetch(@https), qr/;\s*secure/i, 'sessionSecure__false_over_https__is_not_secure';
foreach my $auto ('Auto', ' auto ') {
  setting(session_secure => $auto);
  unlike fetch(), qr/;\s*secure/i, "sessionSecure__'${auto}'_over_http__is_auto";
}
setting(session_secure => 'auto');

is setting('session_expires'), '24 hours', 'sessionExpires__shipped__is_a_day';
fetch();
cmp_ok abs((server_limit() || 0) - 86400), '<', 60, 'sessionExpires__shipped__ends_the_login_on_the_server';
unlike $cookie, qr/;\s*(?:expires|max-age)=/i, 'sessionExpires__shipped__ends_with_the_browser_too';

my $store = Session::Storage::Secure->new(secret_key => setting('session_cookie_key'));
foreach my $case ([60, 'stored', 'current'], [-60, 'nothing', 'expired']) {
  my ($seconds, $expected, $name) = @$case;
  my $value = $store->encode({ id => 1, xt319 => 'stored' }, time + $seconds);
  fetch(Cookie => "dancer.session=$value");
  is $response->content, "before: $expected",
    "sessionCookie__${name}__is_". ($seconds > 0 ? 'accepted' : 'refused');
}

setting(session_expires => 1);
is(Dancer::Session::Cookie->_session_expires_as_duration, 86400, 'sessionExpires__true__is_a_day');

foreach my $off (0, '', undef, '0h', '-1') {
  my $name = defined $off ? "'$off'" : 'null';
  setting(session_expires => $off);
  Dancer::Session::Cookie::init(Dancer::session());
  fetch();
  is server_limit(), undef, "sessionExpires__${name}__is_no_limit";
}

is $response->header('X-Frame-Options'), 'DENY', 'frameOptions__shipped__denies';
is $response->header('Content-Security-Policy'), q{frame-ancestors 'none'},
  'contentSecurityPolicy__shipped__denies_framing';

done_testing;
