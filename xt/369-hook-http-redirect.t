#!/usr/bin/env perl

use strict; use warnings;
no warnings 'once'; # local *glob = sub {} overrides below are single-use by design

# The http hook sends its request to the configured url only. A receiver
# that answers with a redirect is not followed, and the hook job fails with
# a message that names the new location, so the url can be corrected.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Worker::Plugin::Hook::HTTP ();
use HTTP::Tiny;
use MIME::Base64 'encode_base64';
use Dancer qw/:moose :script !pass/;

{
  package FakeJob;
  sub new { my ($class, %vals) = @_; return bless {%vals}, $class }
  sub extra { $_[0]->{extra} }
  sub subaction { return }
  sub is_cancelled { 0 }
  sub is_offline { 0 }
  sub only_namespace { return }
  sub device { return }
}

my $worker = vars->{'workers'}->{'hook'}->{'main'}->{'http'}->{0}->[0];

sub run_hook {
  my ($action_conf, $response) = @_;
  my $client;

  my $orig_new = \&HTTP::Tiny::new;
  local *HTTP::Tiny::new = sub { $client = $orig_new->(@_); return $client };
  local *HTTP::Tiny::request = sub { return $response };

  my $extra = encode_base64( to_json({
    event_data  => { ip => '192.0.2.1' },
    action_conf => { url => 'http://192.0.2.10/event', %$action_conf },
  }), '' );

  return ($worker->( FakeJob->new( extra => $extra ) ), $client);
}

my %moved = (success => '', status => 302, reason => 'Found', content => '',
  headers => { location => 'http://192.0.2.99/elsewhere' });

subtest 'hook_http__client_built__follows_no_redirect' => sub {
  my (undef, $client) = run_hook({ bearer_token => 'not-a-real-token' },
    { success => 1, status => 200, reason => 'OK' });
  is $client->max_redirect, 0, 'the client is told to follow no redirect';
};

subtest 'hook_http__receiver_redirects__fails_and_names_the_location' => sub {
  my ($status) = run_hook({}, \%moved);
  is $status->status, 'error', 'the hook job fails';
  like $status->log, qr/302 Found/, 'with the answer';
  like $status->log, qr{redirect to http://192\.0\.2\.99/elsewhere was not followed},
    'the new location';
  like $status->log, qr/correct the url of the hook/, 'and what to change';
};

subtest 'hook_http__receiver_redirects_without_location__fails' => sub {
  my ($status) = run_hook({}, { %moved, status => 307, reason => 'Temporary Redirect', headers => {} });
  is $status->status, 'error', 'the hook job fails';
  like $status->log, qr/redirect was not followed/, 'and says a redirect was not followed';
};

subtest 'hook_http__ignore_failure_and_receiver_redirects__is_done' => sub {
  my ($status) = run_hook({ ignore_failure => 1 }, \%moved);
  is $status->status, 'done', 'the hook job is done, as for any other failure';
  like $status->log, qr/302 Found/, 'and its log has the answer';
};

subtest 'hook_http__receiver_answers_304__is_not_called_a_redirect' => sub {
  my ($status) = run_hook({}, { %moved, status => 304, reason => 'Not Modified', headers => {} });
  is $status->status, 'error', 'the hook job fails, as before';
  unlike $status->log, qr/redirect/, 'and its log does not speak of a redirect';
};

subtest 'hook_http__receiver_fails__reports_the_content' => sub {
  my ($status) = run_hook({}, { success => '', status => 500, reason => 'Server Error', content => 'broken' });
  is $status->status, 'error', 'the hook job fails';
  is $status->log, 'HTTP Hook: 500 Server Error (broken)', 'with the message as before';
};

done_testing;
