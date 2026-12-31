#!/usr/bin/env perl

# What is done when the failed logins of an account reach the limit. The counting
# itself needs a real user log.

use strict;
use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use HTTP::Request;
use HTTP::Message::PSGI;
use Plack::Util;

our %row = (username => 'someone', password => '{CRYPT}one', ldap => 0, radius => 0, tacacs => 0, token_auth_only => 0);
our (@logged, @from, @named, @certain);
{ package FakeUser;
  our $AUTOLOAD;
  sub in_storage { 1 } sub fullname { '' } sub update { $_[0] } sub DESTROY { }
  sub AUTOLOAD { (my $name = $AUTOLOAD) =~ s/.*:://; return $main::row{$name} }
}
{ package FakeSchema;
  sub resultset { return bless { name => $_[1] }, 'FakeSchema' }
  sub find   { return bless {}, 'FakeUser' }
  sub create { push @main::logged, $_[1]->{event}; push @main::from, $_[1]->{userip};
               push @main::named, $_[1]->{username} }
}

my $limited = 0;
my $checked = 0;
{
  no warnings 'redefine';
  *App::Netdisco::Web::AuthN::schema = sub { return bless {}, 'FakeSchema' };
  *App::Netdisco::Web::AuthN::login_is_limited = sub {
    push @certain, (App::Netdisco::Web::AuthN::_login_address())[1];
    return $limited;
  };
  *App::Netdisco::Web::AuthN::authenticate_user = sub { ++$checked; return $_[1] eq 'right' ? (1, 'users') : () };
  *App::Netdisco::Web::Password::authenticate_user = \&App::Netdisco::Web::AuthN::authenticate_user;
  *App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return bless {}, 'FakeUser' };
  *Dancer::Plugin::Auth::Extensible::user_roles = sub { return wantarray ? () : [] };
}

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';

sub ask {
  my ($method, $path, $cookie, $body, @more) = @_;
  my $env = HTTP::Request->new($method, $path, [
    ($cookie ? (Cookie => $cookie) : ()), @more,
    'Content-Type' => 'application/x-www-form-urlencoded', 'Content-Length' => length($body || ''),
  ], $body || '')->to_psgi;
  $env->{REMOTE_ADDR} = '127.0.0.1';
  my $res = HTTP::Response->from_psgi($app->($env));
  my ($set) = map { m/^([^;]+)/ } $res->header('Set-Cookie');
  return ($res, $set);
}

my ($res, $cookie) = ask(POST => '/login', undef, 'username=someone&password=right');
is $res->code, 302, 'login__right_password__is_accepted';

@logged = (); $checked = 0;
($res) = ask(POST => '/login', undef, 'username=someone&password=wrong');
like $res->decoded_content, qr/Incorrect username or password/, 'login__wrong_password__says_so';
is_deeply \@logged, ['Login Failure (WebUI)'], 'login__wrong_password__is_logged';

$limited = 1; @logged = (); $checked = 0;
($res) = ask(POST => '/login', undef, 'username=someone&password=right');
like $res->decoded_content, qr/Too many failed logins/, 'login__over_the_limit__says_so';
($res) = ask(POST => '/login', undef, 'username=someone&password=right', Accept => 'application/json');
is $res->code, 429, 'login__api_over_the_limit__answers_429';
is $checked, 0, 'login__over_the_limit__does_not_check_the_password';
is_deeply \@logged, [], 'login__over_the_limit__is_not_counted_again';

# the password change form counts too
$limited = 0; @logged = (); $checked = 0;
my $change = 'old=wrong&new=x&confirm=x';
ask(POST => '/password', $cookie, $change);
is_deeply \@logged, ['Login Failure (Password)'], 'changePassword__wrong_password__is_logged';
$limited = 1; @logged = (); $checked = 0;
ask(POST => '/password', $cookie, $change);
is $checked, 0, 'changePassword__over_the_limit__does_not_check_the_password';
$limited = 0;

# with no_auth a wrong password falls back to the guest user
{ local config->{no_auth} = 1;
  @logged = ();
  ask(POST => '/login', undef, 'username=admin&password=wrong');
  is_deeply \@logged, ['Login Failure (WebUI)', 'Login (WebUI)'], 'login__wrong_password_with_no_auth__is_logged';
}

# the address that is counted is the trusted one, and one that clients may
# share is told apart
foreach my $case (['no_proxy',            '192.0.2.7', undef,                    '192.0.2.7', 1],
                  ['made_up_header',      '192.0.2.7', '198.51.100.1',           '192.0.2.7', 0],
                  ['header_not_address',  '192.0.2.7', 'foo',                    '192.0.2.7', 0],
                  ['trusted_proxy',       '127.0.0.1', '203.0.113.9, 192.0.2.8', '192.0.2.8', 1],
                  ['proxy_sends_no_header',  '127.0.0.1', undef,                 '127.0.0.1', 0],
                  ['proxy_sends_no_address', '127.0.0.1', 'foo',                 undef,       0]) {
  my ($what, $peer, $forwarded, $want, $want_certain) = @$case;
  @from = (); @certain = ();
  my $env = HTTP::Request->new(POST => '/login', [
    'Content-Type' => 'application/x-www-form-urlencoded', 'Content-Length' => 32,
    ($forwarded ? ('X-Forwarded-For' => $forwarded) : ()) ], 'username=someone&password=wrong')->to_psgi;
  $env->{CONTENT_LENGTH} = length 'username=someone&password=wrong';
  $env->{REMOTE_ADDR} = $peer;
  is $app->($env)->[0], 200, "login__${what}__answers";
  is $from[0], $want, "login__${what}__logs_the_right_address";
  is $certain[0], $want_certain, "loginAddress__${what}__" . ($want_certain ? 'is_the_clients_own' : 'is_shared');
}

# a logout is logged for the user of the session, from the trusted address
sub logout {
  my ($cookie, $peer, $forwarded) = @_;
  @logged = (); @from = (); @named = ();
  my $env = HTTP::Request->new(GET => '/logout', [
    ($cookie ? (Cookie => $cookie) : ()), ($forwarded ? ('X-Forwarded-For' => $forwarded) : ()) ])->to_psgi;
  $env->{REMOTE_ADDR} = $peer;
  return $app->($env)->[0];
}
is logout(undef, '192.0.2.7', 'foo'), 302, 'logout__no_session__answers';
is_deeply \@logged, [], 'logout__no_session__is_not_logged';
is logout($cookie, '192.0.2.7', 'foo'), 302, 'logout__session__answers';
is_deeply \@logged, ['Logout (WebUI)'], 'logout__session__is_logged';
is $named[0], 'someone', 'logout__session__logs_the_user';
is $from[0], '192.0.2.7', 'logout__session__logs_the_right_address';

done_testing;
