#!/usr/bin/env perl

# A session ends when the credentials of its user change.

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
our $database = 'up';
{ package FakeUser;
  our $AUTOLOAD;
  sub in_storage { 1 } sub fullname { '' } sub update { $_[0] } sub DESTROY { }
  sub AUTOLOAD { (my $name = $AUTOLOAD) =~ s/.*:://; return $main::row{$name} }
}
{ package FakeSchema;
  sub resultset { return bless { name => $_[1] }, 'FakeSchema' }
  sub find   { die "no database\n" if $main::database eq 'down'; return $main::row{username} ? bless({}, 'FakeUser') : undef }
  sub create { 1 }
}

{
  no warnings 'redefine';
  *App::Netdisco::Web::AuthN::schema = sub { return bless {}, 'FakeSchema' };
  *App::Netdisco::Web::AuthN::authenticate_user = sub { return $_[1] eq 'right' ? (1, 'users') : () };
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
sub is_logged_in { return (ask(GET => '/password', shift))[0]->decoded_content =~ m/name="confirm"/ ? 1 : 0 }

my ($res, $cookie) = ask(POST => '/login', undef, 'username=someone&password=right');
is $res->code, 302, 'login__right_password__is_accepted';
is is_logged_in($cookie), 1, 'session__credentials_unchanged__is_accepted';
is is_logged_in(undef), 0, 'session__none__is_refused';

{ local $row{password} = '{CRYPT}two';
  is is_logged_in($cookie), 0, 'session__password_changed__is_refused'; }
{ local $row{ldap} = 1;
  is is_logged_in($cookie), 0, 'session__login_method_changed__is_refused'; }
{ local $row{username} = undef;
  is is_logged_in($cookie), 0, 'session__user_deleted__is_refused'; }
{ local $database = 'down';
  is is_logged_in($cookie), 1, 'session__database_unreachable__is_kept'; }
is is_logged_in($cookie), 1, 'session__credentials_as_before__is_accepted_again';

# a session that holds no stamp
my $unstamped;
{ no warnings 'redefine';
  local *App::Netdisco::Web::AuthN::credential_stamp = sub { return undef };
  (undef, $unstamped) = ask(POST => '/login', undef, 'username=someone&password=right'); }
is is_logged_in($unstamped), 0, 'session__no_stamp__is_refused';
{ local $database = 'down';
  is is_logged_in($unstamped), 0, 'session__no_stamp_and_database_unreachable__is_refused'; }

done_testing;
