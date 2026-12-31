#!/usr/bin/env perl

# The address stored with a port log, user log or job row is the peer that
# connected, or the client a proxy in trusted_proxies forwarded for.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use Dancer qw/:syntax :script !pass/;
use Dancer::Request;
use Dancer::SharedData;
use App::Netdisco::Util::Web qw/logged_client_address job_client_address/;

sub with_request {
  my %env = @_;
  Dancer::SharedData->request( Dancer::Request->new(env => {
    REQUEST_METHOD => 'GET', PATH_INFO => '/', SERVER_NAME => 'localhost',
    SERVER_PORT => 80, 'psgi.url_scheme' => 'http', %env }) );
}

setting(trusted_proxies => ['127.0.0.1']);

# REMOTE_ADDR is what the forwarded header left there
with_request('netdisco.peer_address' => '198.51.100.20',
  REMOTE_ADDR => '10.9.9.9', HTTP_X_FORWARDED_FOR => '10.9.9.9');
is logged_client_address(), '198.51.100.20', 'loggedClientAddress__header_from_an_unlisted_peer__is_the_peer';
is job_client_address(), '198.51.100.20', 'jobClientAddress__header_from_an_unlisted_peer__is_the_peer';

with_request('netdisco.peer_address' => '127.0.0.1',
  REMOTE_ADDR => '198.51.100.20', HTTP_X_FORWARDED_FOR => '198.51.100.20');
is logged_client_address(), '198.51.100.20', 'loggedClientAddress__header_from_a_trusted_proxy__is_the_client';
is job_client_address(), '198.51.100.20', 'jobClientAddress__header_from_a_trusted_proxy__is_the_client';

with_request('netdisco.peer_address' => '127.0.0.1',
  REMOTE_ADDR => 'no address', HTTP_X_FORWARDED_FOR => 'no address');
is logged_client_address(), '127.0.0.1', 'loggedClientAddress__header_that_is_no_address__is_the_peer';

Dancer::SharedData->request(undef);
is logged_client_address(), undef, 'loggedClientAddress__no_request__is_undef';
is job_client_address(), '127.0.0.1', 'jobClientAddress__no_request__is_loopback';

my @stored = `grep -rnE 'userip *=>' lib`;
ok scalar(@stored) >= 9, 'userip__is_stored_in_the_places_this_test_knows';
is_deeply [ grep { m/remote_address/ } @stored ], [], 'userip__is_never_the_forwarded_address_unchecked';

done_testing;
