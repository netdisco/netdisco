#!/usr/bin/env perl

use strict;
use warnings;

# /logout is described as destroying the API key and the session. An API
# client holds no session, only its token, so the token it sends is the one
# to clear. The reply stays 200 and {} in every case.
#
# The real route runs. Only the database edges are faked: the token lookup,
# the user row and the user log.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;

# before the app loads, as its startup tries the database and carries on without
BEGIN {
  require DBI;
  no warnings 'redefine';
  *DBI::connect = sub { die "this test must not open a database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

my (@updates, @logged);

package FakeUser;
sub new        { return bless { username => $_[1] }, $_[0] }
sub username   { return $_[0]->{username} }
sub in_storage { return 1 }
sub update     { push @updates, [ $_[0]->username, $_[1] ]; return $_[0] }
sub discard_changes { return $_[0] }

# no user row is found by name, and the user log records what it is given
package FakeSchema;
sub new       { return bless {}, $_[0] }
sub resultset { return $_[0] }
sub find      { return undef }
sub create    { push @logged, [ $_[1]->{username}, $_[1]->{event} ]; return $_[0] }

package main;

# after the use lines, as Dancer switches warnings back on when imported
no warnings qw/once redefine/; # the glob overrides below are deliberate

*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub {
  return (($_[1] || '') eq 'goodtoken' ? FakeUser->new('apiuser') : undef);
};
*App::Netdisco::Web::AuthN::schema = sub { return FakeSchema->new };

sub logout {
  my @authorization = @_;
  @updates = @logged = ();
  Dancer::Cookies->init; # Dancer::Test keeps the cookie jar between requests
  return dancer_response(GET => '/logout', {
    headers => [ 'Accept' => 'application/json', @authorization ],
  });
}

sub is_empty_reply {
  my $res = shift;
  is $res->status, 200, 'the reply is 200';
  is_deeply from_json($res->content), {}, 'with an empty object';
}

subtest 'logout__valid_token_and_no_session__clears_that_token' => sub {
  is_empty_reply(logout('Authorization' => 'goodtoken'));
  is_deeply \@updates, [[ 'apiuser', { token => undef, token_from => undef } ]],
    'the token of its user is cleared';
  is_deeply \@logged, [[ 'apiuser', 'Logout (API)' ]], 'and the logout is logged';
};

subtest 'logout__valid_token_and_a_session_that_is_not_current__clears_that_token' => sub {
  @updates = @logged = ();
  # a login without the credential stamp, as an earlier release left it
  session(logged_in_user => 'olduser');
  my $res = dancer_response(GET => '/logout', {
    headers => [ 'Accept' => 'application/json', 'Authorization' => 'goodtoken' ],
  });
  is_empty_reply($res);
  is_deeply \@updates, [[ 'apiuser', { token => undef, token_from => undef } ]],
    'the token of its user is cleared';
};

subtest 'logout__invalid_token_and_no_session__changes_nothing' => sub {
  is_empty_reply(logout('Authorization' => 'badtoken'));
  is_deeply [ @updates, @logged ], [], 'nothing is cleared or logged';
};

subtest 'logout__no_token_and_no_session__changes_nothing' => sub {
  is_empty_reply(logout());
  is_deeply [ @updates, @logged ], [], 'nothing is cleared or logged';
};

sub logout_with_session {
  my %session = @_;
  @updates = @logged = ();
  Dancer::Cookies->init;
  session($_ => $session{$_}) for keys %session;
  return dancer_response(GET => '/logout', { headers => [ 'Accept' => 'application/json' ] });
}

# FakeSchema finds no row, as for the guest of no_auth or a user that a proxy
# names without validate_remote_user; such a session is current all the same
subtest 'logout__current_session_of_user_with_no_row__is_logged' => sub {
  is_empty_reply(logout_with_session(logged_in_user => 'guest',
    logged_in_stamp => App::Netdisco::Web::AuthN::credential_stamp('guest')));
  is_deeply \@logged, [[ 'guest', 'Logout (API)' ]], 'the logout is logged';
};

subtest 'logout__session_made_before_credentials_changed__is_not_logged' => sub {
  is_empty_reply(logout_with_session(logged_in_user => 'alice', logged_in_stamp => 'an-earlier-stamp'));
  is_deeply [ @updates, @logged ], [], 'nothing is cleared or logged';
};

subtest 'logout__session_with_no_stamp__is_not_logged' => sub {
  is_empty_reply(logout_with_session(logged_in_user => 'olduser'));
  is_deeply [ @updates, @logged ], [], 'nothing is cleared or logged';
};

done_testing;
