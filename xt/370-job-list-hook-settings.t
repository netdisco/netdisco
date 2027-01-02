#!/usr/bin/env perl

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

# A hook job carries the hook's settings in its subaction until it has run,
# and they can hold passwords and tokens. The Job Queue page and
# GET /api/v1/queue/jobs list it empty. An exec hook then stores its result
# there, which is documented and still listed, without the command.
#
# Only the DB edges are faked, as in xt/98: the token, the roles and the
# rows. The routes, the template and the JSON are the real ones.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Util::JobAction 'without_hook_settings';
use Dancer ':tests';
use Dancer::Test;
use MIME::Base64 'encode_base64';

my $settings = encode_base64('{"action_conf":{"bearer_token":"not-a-real-token"}}', '');
my $result   = '{"result":0,"stdout":"exec-hook-output","cmd":["/bin/true","exec-hook-secret"]}';
my $listed   = '{"result":0,"stdout":"exec-hook-output"}';

sub job_rows {
  my $job = 0;
  return map { { job => ++$job, status => 'queued', %$_ } } (
    { action => 'hook::http',  subaction => $settings },
    { action => 'hook::exec',  subaction => $settings },
    { action => 'Hook::Exec',  subaction => $settings },
    { action => 'hook',        subaction => $settings },
    { action => 'hook::exec',  subaction => $result, status => 'done' },
    { action => 'hook::exec',  subaction => $settings, status => 'error' },
    { action => 'hook::exec',  subaction => undef, status => 'error' },
    { action => 'discover',    subaction => 'discover-option' },
    { action => 'hookup::run', subaction => 'other-option' },
    { action => 'macsuck',     subaction => undef },
  );
}

subtest 'without_hook_settings__hook_jobs_among_others__keeps_only_a_result' => sub {
  my @rows = without_hook_settings(job_rows());
  is scalar @rows, 10, 'every job is still listed';
  is_deeply [ map { $_->{subaction} } @rows ],
    ['', '', '', '', $listed, '', '', 'discover-option', 'other-option', undef],
    'the settings are gone, and the result of an exec hook has no command';
  is_deeply [ map { $_->{job} } @rows ], [1 .. 10], 'the other columns are as they were';
};

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

package FakeRS;
sub new        { return bless { name => $_[1] }, $_[0] }
sub search     { return $_[0] }
sub with_times { return $_[0] }
sub hri        { return $_[0] }
sub count      { return 0 }
sub all        { return $_[0]{name} eq 'Admin' ? main::job_rows() : () }

package FakeSchema;
sub new       { return bless {}, $_[0] }
sub resultset { return FakeRS->new($_[1]) }

package main;

no warnings 'redefine';
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub { FakeUser->new('admin') };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'admin' } };
*Dancer::Plugin::Auth::Extensible::user_roles = sub {
  my @r = qw/api api_admin admin/; return wantarray ? @r : [@r] };
*App::Netdisco::Web::API::Queue::schema = sub { FakeSchema->new };
*App::Netdisco::Web::Plugin::AdminTask::JobQueue::schema = sub { FakeSchema->new };
*App::Netdisco::Web::Plugin::AdminTask::JobQueue::jq_log = sub { return job_rows() };

# see xt/97: Dancer::Test does not reset the cookie jar between requests
sub fresh_request { Dancer::Cookies->init; return dancer_response(@_) }

subtest 'api_queue_jobs__hook_jobs_listed__answers_no_settings' => sub {
  my $res = fresh_request(GET => '/api/v1/queue/jobs', { headers => [
    'Authorization' => 'token', 'Accept' => 'application/json' ] });
  is $res->status, 200, 'GET /api/v1/queue/jobs answers';

  my $jobs = from_json($res->content);
  is scalar @$jobs, 10, 'with every job';
  ok exists $jobs->[0]{subaction}, 'a hook job still has the subaction key';
  is_deeply [ map { $_->{subaction} } @$jobs ],
    ['', '', '', '', $listed, '', '', 'discover-option', 'other-option', undef],
    'and only the settings of the hook jobs are left out';
  unlike $res->content, qr/\Q$settings\E/, 'the settings are not in the reply';
  unlike $res->content, qr/exec-hook-secret/, 'nor is the command of an exec hook';
};

subtest 'job_queue_page__hook_jobs_listed__shows_no_settings' => sub {
  set trust_x_remote_user => 1;
  # X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
  local $ENV{REMOTE_ADDR} = '127.0.0.1';
  # Dancer::Test drops a dashed name from its headers argument (see xt/57)
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';

  my $res = fresh_request(GET => '/ajax/content/admin/jobqueue', {
    headers => [ 'X-REMOTE_USER' => 'admin' ] });
  is $res->status, 200, 'the Job Queue page answers';
  unlike $res->content, qr/\Q$settings\E/, 'the settings are not on the page';
  unlike $res->content, qr/exec-hook-secret/, 'nor is the command of an exec hook';
  like $res->content, qr/exec-hook-output/, 'the result of an exec hook is';
  like $res->content, qr/discover-option/, 'the subaction of another job is';
};

done_testing;
