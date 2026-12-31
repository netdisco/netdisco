#!/usr/bin/env perl

# With the login left to a proxy, or with no_auth, a request that changes something
# must come from Netdisco's own pages.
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

my (@queued, @warnings, $content_type);
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return ($_[1] eq 'goodtoken' ? FakeUser->new('apiuser') : undef);
};
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return FakeUser->new($_[1]) };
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

  @queued = @warnings = ();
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

# as shipped, with the cookie or a token as the login
isnt((send_with(undef, \@FORM, @CROSS))[0], 403, 'form__as_shipped__has_no_such_check');
is((send_with(undef, \@API, @CROSS, Authorization => 'goodtoken'))[1], 1,
  'api__as_shipped_with_a_token__queues_the_job');

done_testing;
