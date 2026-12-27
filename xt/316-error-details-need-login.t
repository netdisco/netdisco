#!/usr/bin/env perl

# With show_errors on, only a user who has logged in sees the detailed error page.

use strict;
use warnings;
no warnings qw/once redefine/;

BEGIN {
  require Cwd;
  $ENV{DANCER_ENVDIR} = '/dev/null';
  $ENV{DANCER_PUBLIC} ||= Cwd::getcwd() . '/share/public';

  # or it would use whatever database this host has
  require DBI;
  *DBI::connect = sub { die "no database in this test\n" };
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use HTTP::Request ();
use HTTP::Message::PSGI ();
use Plack::Util ();
use Session::Storage::Secure ();
use Dancer qw/:script !pass/;
no warnings qw/once redefine/; # Dancer turns every warning back on

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';
config->{device_auth} = [{ tag => 'x', community => 's3cret' }];
config->{$_} = 0 for qw/trust_x_remote_user trust_remote_user no_auth/;

my $cookies = Session::Storage::Secure->new(secret_key => setting('session_cookie_key'));

sub error_page {
  my ($method, $path, $session, %settings) = @_;
  %settings = (show_errors => 1, %settings);
  local @{ config() }{ keys %settings } = values %settings;

  my $request = HTTP::Request->new($method => "http://netdisco.example$path");
  $request->header(Cookie => (setting('session_name') || 'dancer.session')
    . '=' . $cookies->encode({ id => 1, %$session })) if $session;
  if ($method eq 'POST') {
    $request->content_type('application/x-www-form-urlencoded');
    $request->content('username=someone&password=wrong');
    $request->content_length(length $request->content);
  }
  my $env = $request->to_psgi;
  $env->{REMOTE_ADDR} = '192.0.2.1';

  my $response = $app->($env);
  my $body = $response->[2];
  $body = join '', (ref [] eq ref $body ? @$body : do { local $/; readline $body });
  is $response->[0], 500, "$method $path fails";
  return $body;
}

my $DETAILS = qr/s3cret|class="title"|no database in this test/;
my %user  = (logged_in_user => 'someone', logged_in_user_realm => 'users', logged_in_stamp => 'now');
my %guest = (%user, logged_in_user => 'guest');

foreach my $request (['GET', '/logout'], ['POST', '/login']) {
  my $body = error_page(@$request);
  unlike $body, $DETAILS, "error_page__@{$request}_without_login__has_no_details";
  like $body, qr/something went wrong/, "error_page__@{$request}_without_login__is_the_ordinary_page";
}
unlike error_page('GET', '/logout', { theme => 'x' }), $DETAILS,
  'error_page__session_without_user__has_no_details';
like error_page('GET', '/logout', \%user), qr/s3cret/,
  'error_page__logged_in_user__has_the_details';

{
  # the routes above are not checked for a session that a new password has ended
  my $stamp = 'now';
  local *App::Netdisco::Web::AuthN::credential_stamp = sub { return $stamp };
  like error_page('GET', '/logout', \%user), qr/s3cret/, 'error_page__current_session__has_the_details';
  $stamp = 'later';
  unlike error_page('GET', '/logout', \%user), $DETAILS, 'error_page__ended_session__has_no_details';

  local *App::Netdisco::Web::AuthN::credential_stamp = sub { die "broken\n" };
  unlike error_page('GET', '/logout', \%user), $DETAILS, 'error_page__check_that_fails__has_no_details';
}

# with no_auth everyone is given the session of the guest user
unlike error_page('GET', '/logout', \%guest, no_auth => 1), $DETAILS,
  'error_page__guest_of_no_auth__has_no_details';
# the account is looked up whatever its case, and the session has its own spelling
unlike error_page('GET', '/logout', { %guest, logged_in_user => 'Guest' }, no_auth => 1), $DETAILS,
  'error_page__guest_in_other_case__has_no_details';
like error_page('GET', '/logout', \%user, no_auth => 1), qr/s3cret/,
  'error_page__user_who_logged_in_despite_no_auth__has_the_details';

unlike error_page('GET', '/logout', \%user, show_errors => 0), $DETAILS,
  'error_page__show_errors_off__has_no_details';

done_testing;
