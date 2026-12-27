#!/usr/bin/env perl

use strict;
use warnings;

# POST /api/v1/user takes a JSON body, so username and token_acl can arrive as
# something other than a string, and only a string may reach the database. The
# request is refused whole: no user is created and no token is issued.
#
# The real route and role check run. Only the database edges are faked, and
# they record what they were asked to store.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use lib 'xt/lib';
use Test::More 0.88;

# before the app loads, as its startup tries the database and carries on without
my $connects;
BEGIN {
  require DBI;
  no warnings 'redefine';
  *DBI::connect = sub { $connects++; die "this test must not open a database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;
use Test::Netdisco::ManagedACL 'stub_managed_config';

config->{logger} = 'null';

package FakeUser;
sub new { my ($c, %a) = @_; return bless {%a}, $c }
sub username        { $_[0]->{username} }
sub token           { $_[0]->{token} }
sub token_no_expire { 0 }
sub token_acl       { $_[0]->{token_acl} }
sub discard_changes { $_[0] }

my (@lookups, @updates);
sub update {
  my ($self, $data) = @_;
  push @updates, $data;
  $self->{$_} = $data->{$_} for grep { exists $data->{$_} } qw/token token_acl/;
  return $self;
}

package FakeSchema;
sub new       { return bless {}, $_[0] }
sub resultset { return $_[0] }
sub find_or_create {
  my ($self, $data) = @_;
  push @lookups, $data;
  return FakeUser->new(%$data);
}

package main;

# after the use lines, as Dancer switches warnings back on when imported
no warnings qw/once redefine/; # the glob overrides below are deliberate

my @roles = qw/api api_admin/;
# the route asks about the stored token too, and a new user has none
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return (($_[1] || '') eq 'goodtoken' ? FakeUser->new(username => 'admin') : undef);
};
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'admin' } };
*Dancer::Plugin::Auth::Extensible::user_roles = sub { return wantarray ? @roles : [@roles] };
*App::Netdisco::Web::API::User::schema = sub { return FakeSchema->new };
stub_managed_config(version => 1); # otherwise read on every request

$connects = 0; # startup is over, so from here on any attempt is a fault

sub post_user {
  my $body = shift;
  @lookups = @updates = ();
  Dancer::Cookies->init; # Dancer::Test keeps the cookie jar between requests
  return dancer_response(POST => '/api/v1/user', {
    headers => [ 'Authorization' => 'goodtoken',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => $body,
  });
}

my @not_strings = ('{"name":"office"}', '{}', '["office"]', '[]', 'true');

sub is_refused {
  my ($body, $field) = @_;
  my $res = post_user($body);
  is $res->status, 400, "$body is a bad request";
  is from_json($res->content)->{error}, "$field must be a string",
    'and the reply says what to send';
  is_deeply [@lookups, @updates], [], 'and nothing is looked up or stored';
}

subtest 'post_user__username_is_not_a_string__is_refused' => sub {
  is_refused(qq/{"username":$_}/, 'username') for @not_strings;
  is_refused(qq/{"username":$_,"revoke":true}/, 'username') for @not_strings;
};

subtest 'post_user__token_acl_is_not_a_string__is_refused' => sub {
  is_refused(qq/{"username":"svc","token_acl":$_}/, 'token_acl')
    for @not_strings, 'false';
  is_refused('{"username":"svc","token_acl":{"name":"office"},"revoke":true}', 'token_acl');
};

subtest 'post_user__both_are_strings__are_stored_as_sent' => sub {
  my $res = post_user('{"username":"svc","token_acl":"office"}');
  is $res->status, 200, 'the request succeeds';
  is_deeply \@lookups, [{ username => 'svc' }], 'the user is looked up by name';
  is scalar @updates, 1, 'and updated once';
  is $updates[0]->{token_acl}, 'office', 'with the ACL name';
  ok $updates[0]->{token}, 'and a token';

  my $reply = from_json($res->content);
  is $reply->{username}, 'svc', 'the reply names the user';
  is $reply->{token_acl}, 'office', 'and the ACL';
  is $reply->{api_key}, $updates[0]->{token}, 'and gives the token';
};

subtest 'post_user__token_acl_is_empty__is_stored' => sub {
  my $res = post_user('{"username":"svc","token_acl":""}');
  is $res->status, 200, 'the request succeeds';
  is $updates[0]->{token_acl}, '', 'an empty name clears the ACL';
};

subtest 'post_user__no_token_acl__leaves_the_stored_one_alone' => sub {
  foreach my $body ('{"username":"svc"}', '{"username":"svc","token_acl":null}') {
    my $res = post_user($body);
    is $res->status, 200, "$body succeeds";
    ok $updates[0]->{token}, 'and a token is issued';
    ok !exists $updates[0]->{token_acl}, 'without touching the ACL name';
  }
};

subtest 'post_user__revoke__clears_the_token' => sub {
  my $res = post_user('{"username":"svc","revoke":true}');
  is $res->status, 200, 'the request succeeds';
  is scalar @updates, 1, 'the user is updated once';
  ok((exists $updates[0]->{token} and not defined $updates[0]->{token}),
    'and the token is cleared');
};

subtest 'post_user__no_username__is_refused' => sub {
  my $res = post_user('{"token_acl":"office"}');
  is $res->status, 400, 'a bad request';
  like $res->content, qr/Missing username/, 'that says why';
};

is $connects, 0, 'no request tried to open a database';

done_testing;
