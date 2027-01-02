#!/usr/bin/env perl

# A request that changes something must come from Netdisco's own pages. The API is
# left out, unless the login is left to a proxy or there is none (no_auth). So must
# a logout, which clears the API token.
#
# The requests go through the real web application, with the middleware that
# bin/netdisco-web-fg installs. Only the user, its roles, the database and the
# queue insert are faked.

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
use App::Netdisco::Web::Auth::Provider::DBIC;
use HTTP::Request ();
use HTTP::Message::PSGI ();
use Plack::Util ();
use Dancer qw/:script !pass/;
no warnings qw/once redefine/; # Dancer turns every warning back on

{
  package FakeUser;
  sub new { return bless { username => $_[1] }, $_[0] }
  sub username { return $_[0]->{username} }

  package FakeSchema;
  sub new { return bless {}, $_[0] }
  sub resultset { return $_[0] }
  sub create { return 1 }
}

my (@queued, @warnings, @logins, @cleared, $has_session, $content_type);
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return ($_[1] eq 'goodtoken' ? FakeUser->new('apiuser') : undef);
};
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return FakeUser->new($_[1]) };
*App::Netdisco::Web::AuthN::login_is_limited = sub { return 0 };
*App::Netdisco::Web::AuthN::log_login_event = sub { return 1 };
*App::Netdisco::Web::AuthN::authenticate_user = sub { push @logins, $_[0]; return };
*App::Netdisco::Web::AuthN::credential_stamp = sub { return 'unchanged' };
*App::Netdisco::Web::AuthN::warning = sub { push @warnings, $_[0] };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles = sub {
  my @roles = qw/admin port_control api api_admin/;
  return wantarray ? @roles : [@roles];
};
foreach my $package (qw/AdminTask API::Queue/) {
  no strict 'refs';
  *{"App::Netdisco::Web::${package}::jq_insert"} = sub {
    push @queued, (ref [] eq ref $_[0] ? @{ $_[0] } : $_[0]);
    return 1;
  };
}
*App::Netdisco::Web::AdminTask::schema = sub { return FakeSchema->new };

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';
config->{$_} = 0 for qw/trust_x_remote_user trust_remote_user no_auth/;

my $HOST = 'netdisco.example';
my @FORM = (POST => '/admin/macsuck', 'device=192.0.2.1',
            'Content-Type' => 'application/x-www-form-urlencoded');
my @API  = (POST => '/api/v1/queue/jobs', '[{"device":"192.0.2.1","action":"macsuck"}]',
            'Content-Type' => 'text/plain');

# returns the HTTP status, and the number of jobs queued
sub send_with {
  my ($login, $request, @headers) = @_;
  my ($method, $path, $body, @more) = @$request;
  local config->{$login} = 1 if $login;
  local $ENV{REMOTE_USER} = 'someone' if ($login || '') eq 'trust_remote_user';
  push @headers, 'X-REMOTE_USER' => 'someone' if ($login || '') eq 'trust_x_remote_user';
  unshift @headers, Host => $HOST unless grep { $_ eq 'Host' } @headers;

  @queued = @warnings = @logins = ();
  my $env = HTTP::Request->new($method, "http://$HOST$path",
    [@more, @headers, 'Content-Length' => length $body], $body)->to_psgi;
  $env->{REMOTE_ADDR} = '127.0.0.1';
  my $response = $app->($env);
  $content_type = { @{ $response->[1] } }->{'Content-Type'} || '';
  return ($response->[0], scalar @queued);
}

my @CROSS = ('Origin' => 'https://evil.example', 'Sec-Fetch-Site' => 'cross-site');
my @SAME  = ('Origin' => "https://$HOST", 'Sec-Fetch-Site' => 'same-origin');

foreach my $login (qw/trust_x_remote_user trust_remote_user no_auth/) {
  my %request = (form => \@FORM, api => \@API);
  foreach my $kind (sort keys %request) {
    is_deeply [send_with($login, $request{$kind}, @CROSS)], [403, 0],
      "${kind}__${login}_and_another_site__is_refused";
    is scalar @warnings, 1, "${kind}__${login}_and_another_site__warns_once";
    is((send_with($login, $request{$kind}, @SAME))[1], 1,
      "${kind}__${login}_and_own_page__queues_the_job");
    is scalar @warnings, 0, "${kind}__${login}_and_own_page__is_silent";
    is((send_with($login, $request{$kind}))[1], 1,
      "${kind}__${login}_and_script_without_browser_headers__queues_the_job");
  }
}

my @cases = (
  # name, 1 if accepted, headers
  ['sibling_site',         0, 'Sec-Fetch-Site' => 'same-site', Origin => 'https://other.example'],
  ['typed_by_the_user',    1, 'Sec-Fetch-Site' => 'none'],
  ['unknown_value',        0, 'Sec-Fetch-Site' => 'whatever'],
  # over HTTPS the browser compared the sites, so the proxy need not pass Host
  ['same_origin_and_changed_host', 1, 'Sec-Fetch-Site' => 'same-origin',
    Origin => "https://$HOST", Host => 'localhost:5000'],
  # without HTTPS only Origin is there
  ['other_origin',         0, Origin => 'http://evil.example'],
  ['null_origin',          0, Origin => 'null'],
  ['empty_origin',         0, Origin => ''],
  ['origin_with_our_name_in_front', 0, Origin => "http://$HOST.evil.example"],
  ['origin_with_our_name_as_user',  0, Origin => "http://$HOST\@evil.example"],
  ['origin_with_our_name_at_the_end', 0, Origin => "http://evil-$HOST"],
  ['own_origin',           1, Origin => "http://$HOST"],
  ['own_origin_in_capitals', 1, Origin => 'http://NetDisco.Example'],
  ['own_origin_with_port', 1, Origin => "http://$HOST:8080"],
  ['own_origin_and_host_with_port', 1, Origin => "http://$HOST:5000", Host => "$HOST:5000"],
  ['ipv6_origin',          1, Origin => 'http://[2001:db8::1]:5000', Host => '[2001:db8::1]:5000'],
  ['other_ipv6_origin',    0, Origin => 'http://[2001:db8::2]', Host => '[2001:db8::1]'],
  ['proxy_that_names_the_host', 1, Origin => "http://$HOST",
    Host => 'localhost:5000', 'X-Forwarded-Host' => $HOST],
  ['two_proxies',          1, Origin => "http://$HOST",
    Host => 'localhost:5000', 'X-Forwarded-Host' => "$HOST, inner.example"],
  ['proxy_that_hides_the_host', 0, Origin => "http://$HOST", Host => 'localhost:5000'],
);
foreach my $case (@cases) {
  my ($name, $accepted, @headers) = @$case;
  is((send_with('trust_x_remote_user', \@FORM, @headers))[1], $accepted,
    "form__${name}__is_" . ($accepted ? 'accepted' : 'refused'));
}

send_with('trust_x_remote_user', \@FORM, Origin => "http://$HOST", Host => 'localhost:5000');
like $warnings[0], qr/\Q$HOST\E.*\bHost\b.*X-Forwarded-Host/s,
  'form__proxy_that_hides_the_host__warning_says_what_to_pass_on';

send_with('trust_x_remote_user', \@FORM, Origin => 'null');
like $warnings[0], qr/Referrer-Policy/, 'form__null_origin__warning_names_the_likely_header';
unlike $warnings[0], qr/X-Forwarded-Host/, 'form__null_origin__warning_does_not_blame_the_host';

send_with('no_auth', \@FORM, Origin => 'http://evil.example' . ('x' x 5000));
cmp_ok length $warnings[0], '<', 1000, 'form__very_long_origin__warning_is_short';

# a browser sends a cached Basic login by itself, so the header proves nothing
is_deeply [send_with('trust_x_remote_user', \@API, @CROSS, Authorization => 'goodtoken')], [403, 0],
  'api__delegated_login_and_authorization_from_another_site__is_refused';
is_deeply [send_with('no_auth', [POST => '/t/netdisco/admin/macsuck', @FORM[2 .. 4]], @CROSS)], [403, 0],
  'form__tenant_path_and_another_site__is_refused';

foreach my $request ([POST => '/login'], [POST => '/password'], [PUT => '/api/v1/object/device/192.0.2.1/arps'],
                     [DELETE => '/api/v1/queue/jobs'],
                     [POST => '/ajax/control/admin/acleditor/add']) {
  is((send_with('no_auth', [@$request, ''], @CROSS))[0], 403,
    lc("$request->[0]_$request->[1]") . '__no_auth_and_another_site__is_refused');
}

foreach my $path ('/api/v1/queue/jobs', '/t/netdisco/api/v1/queue/jobs') {
  is((send_with('no_auth', [POST => $path, @API[2 .. 4]], @CROSS))[0], 403,
    "post_${path}__another_site__is_refused");
  like $content_type, qr{^application/json}, "post_${path}__another_site__answers_in_json";
}

foreach my $method (qw/GET HEAD OPTIONS/) {
  send_with('no_auth', [$method => '/theme.css', ''], @CROSS);
  is scalar @warnings, 0, "\L$method\E__link_from_another_site__is_not_refused";
}

# /logout is a GET that changes something
{
  package LogoutUser;
  our @ISA = ('FakeUser');
  sub in_storage { return 1 }
  sub update { push @cleared, $_[0]->username; return $_[0] }
  sub discard_changes { return $_[0] }

  package LogoutSchema;
  our @ISA = ('FakeSchema');
  sub find { return LogoutUser->new($_[1]->{username} || 'nobody') }
}
*App::Netdisco::Web::AuthN::schema = sub { return LogoutSchema->new };
*App::Netdisco::Web::AuthN::_session_is_current = sub { return $has_session };
*App::Netdisco::Web::AuthN::_token_user = sub {
  return ((request->header('Authorization') || '') eq 'goodtoken' ? LogoutUser->new('apiuser') : undef);
};

sub logout_with {
  my ($login, $path, @headers) = @_;
  @cleared = ();
  my ($status) = send_with($login, [GET => $path, ''], @headers);
  return ($status, scalar @cleared);
}

my @SITE = ('Sec-Fetch-Site' => 'cross-site'); # a followed link has no Origin
foreach my $login (undef, qw/trust_x_remote_user trust_remote_user no_auth/) {
  my $name = $login || 'as_shipped';
  $has_session = 1;
  is_deeply [logout_with($login, '/logout', @SITE)], [403, 0],
    "logout__${name}_and_another_site__is_refused_and_keeps_the_token";
  is scalar @warnings, 1, "logout__${name}_and_another_site__warns_once";
  is_deeply [logout_with($login, '/logout', 'Sec-Fetch-Site' => 'same-origin')], [302, 1],
    "logout__${name}_and_own_page__clears_the_token";
}

foreach my $case (
  ['sibling_site',      [403, 0], 'Sec-Fetch-Site' => 'same-site'],
  ['typed_by_the_user', [302, 1], 'Sec-Fetch-Site' => 'none'],
  ['no_browser_headers', [302, 1]],
  ['same_origin_and_changed_host', [302, 1], 'Sec-Fetch-Site' => 'same-origin', Host => 'localhost:5000'],
) {
  my ($name, $expected, @headers) = @$case;
  $has_session = 1;
  is_deeply [logout_with(undef, '/logout', @headers)], $expected, "logout__${name}__"
    . ($expected->[1] ? 'clears_the_token' : 'is_refused_and_keeps_the_token');
}

@cleared = ();
is((send_with(undef, [HEAD => '/logout', ''], @SITE))[0], 403, 'head_logout__another_site__is_refused');
is scalar @cleared, 0, 'head_logout__another_site__keeps_the_token';
is((logout_with('no_auth', '/t/netdisco/logout', @SITE))[1], 0,
  'logout__tenant_path_and_another_site__keeps_the_token');
is((logout_with('no_auth', '/t/netdisco/logout', 'Sec-Fetch-Site' => 'same-origin'))[1], 1,
  'logout__tenant_path_and_own_page__clears_the_token');

$has_session = 0;
my @TOKEN = (Accept => 'application/json', Authorization => 'goodtoken');
is_deeply [logout_with(undef, '/logout', @TOKEN)], [200, 1], 'logout__api_client_with_a_token__clears_the_token';
is_deeply [logout_with(undef, '/logout', @TOKEN, @SITE)], [403, 0],
  'logout__token_and_another_site__is_refused_and_keeps_the_token';
like $content_type, qr{^application/json}, 'logout__another_site_asking_for_json__answers_in_json';

# as shipped, with the login form
my @LOGIN = (POST => '/login', 'username=someone&password=secret',
             'Content-Type' => 'application/x-www-form-urlencoded');
is_deeply [send_with(undef, \@LOGIN, @CROSS)], [403, 0], 'login__as_shipped_and_another_site__is_refused';
is scalar @warnings, 1, 'login__as_shipped_and_another_site__warns_once';
is scalar @logins, 0, 'login__as_shipped_and_another_site__does_not_try_the_password';
is((send_with(undef, \@LOGIN, Origin => "http://$HOST", Host => 'localhost:5000'))[0], 403,
  'login__as_shipped_and_proxy_that_hides_the_host__is_refused');
like $warnings[0], qr/X-Forwarded-Host/,
  'login__as_shipped_and_proxy_that_hides_the_host__warning_says_what_to_pass_on';

my %own = (
  own_page => \@SAME,
  own_page_without_https => [Origin => "http://$HOST"],
  script_without_browser_headers => [],
  https_and_changed_host => [@SAME, Host => 'localhost:5000'],
);
foreach my $case (sort keys %own) {
  isnt((send_with(undef, \@LOGIN, @{ $own{$case} }))[0], 403, "login__as_shipped_and_${case}__is_not_refused");
  is_deeply \@logins, ['someone'], "login__as_shipped_and_${case}__tries_the_password";
}

foreach my $request (\@FORM, [POST => '/t/netdisco/admin/macsuck', @FORM[2 .. 4]],
                     [POST => '/t/netdisco/login', @LOGIN[2 .. 4]], [POST => '/password', ''],
                     [POST => '/ajax/control/admin/acleditor/add', ''],
                     [POST => '/t/netdisco/ajax/control/admin/acleditor/add', '']) {
  is_deeply [send_with(undef, $request, @CROSS)], [403, 0],
    "post_$request->[1]__as_shipped_and_another_site__is_refused";
  is scalar @logins, 0, "post_$request->[1]__as_shipped_and_another_site__does_not_try_a_password";
}
# this looks like an API request to request_is_api
my @JSON_LOGIN = (POST => '/login', 'username=someone&password=secret&return_url=/api/', @LOGIN[3, 4]);
is_deeply [send_with(undef, \@JSON_LOGIN, @CROSS, Accept => 'application/json')], [403, 0],
  'login__as_shipped_and_another_site_asking_for_json__is_refused';
is scalar @logins, 0, 'login__as_shipped_and_another_site_asking_for_json__does_not_try_the_password';

# the API takes no cookie then, only a token, which another site does not have
foreach my $path ('/api/v1/queue/jobs', '/t/netdisco/api/v1/queue/jobs') {
  my @request = (POST => $path, @API[2 .. 4]);
  isnt((send_with(undef, \@request, @CROSS, Authorization => 'goodtoken'))[0], 403,
    "post_${path}__as_shipped_with_a_token__is_not_refused");
  is((send_with(undef, \@request, @CROSS))[0], 401, "post_${path}__as_shipped_without_a_token__needs_one");
}
is((send_with(undef, \@API, @CROSS, Authorization => 'goodtoken'))[1], 1,
  'api__as_shipped_with_a_token__queues_the_job');

done_testing;
