#!/usr/bin/env perl

# token_acl in an API login must be a string that names an ACL. Anything else is
# refused with a 400.
#
# The real route runs. Only its database edges are faked, and the user row
# records what it was asked to store.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing'; }

use lib 'xt/lib';
use Test::More 0.88;
use MIME::Base64 'encode_base64';

# before the app loads, as its startup tries the database and carries on without
my $connects;
BEGIN {
  require DBI;
  no warnings 'redefine';
  *DBI::connect = sub { $connects++; die "this test must not open a database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
# loaded now so that its subs exist to be replaced; the auth plugin would
# otherwise require it on the first request and put the real ones back
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;
use Test::Netdisco::ManagedACL 'stub_managed_config';

{ package Test::FakeUser;
  sub new { my ($c, %a) = @_; return bless { %a, updates => [] }, $c }
  sub username        { $_[0]->{username} }
  sub fullname        { $_[0]->{fullname} }
  sub token           { $_[0]->{token} }
  sub token_no_expire { 0 }
  sub token_acl       { $_[0]->{token_acl} }
  sub discard_changes { $_[0] }
  sub update {
      my ($self, $data) = @_;
      push @{ $self->{updates} }, $data;
      $self->{$_} = $data->{$_} for grep { exists $data->{$_} } qw/token token_acl/;
      return $self;
  }
}
{ package Test::FakeSchema;
  sub new       { return bless {}, shift }
  sub resultset { return $_[0] }
  sub create    { return $_[0] }
}

# after the use lines, as Dancer switches warnings back on when imported
no warnings qw/once redefine/; # the glob overrides below are deliberate

my $PASSWORD = 'made-up-for-this-test';
my $user;

*App::Netdisco::Web::Auth::Provider::DBIC::authenticate_user  = sub { return $_[2] eq $PASSWORD };
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details   = sub { return $user };
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub { return undef };
*App::Netdisco::Web::AuthN::schema = sub { return Test::FakeSchema->new };
stub_managed_config(version => 1);

$connects = 0; # startup is over, so from here on any attempt is a fault

# returns the response and the update that issued a token, if there was one
sub login_with_body {
  my $body = shift;
  $user = Test::FakeUser->new(username => 'apiuser', fullname => 'API User');
  Dancer::Cookies->init; # Dancer::Test keeps the cookie jar between requests

  my $response = dancer_response(POST => '/login', {
    body    => $body,
    headers => [
      'Accept'        => 'application/json',
      'Content-Type'  => 'application/json',
      'Authorization' => 'Basic '. encode_base64("apiuser:$PASSWORD", ''),
    ],
  });

  my ($issued) = grep { exists $_->{token_from} } @{ $user->{updates} };
  return ($response, $issued);
}

subtest 'login__token_acl_is_not_a_string__is_refused' => sub {
  foreach my $value ('{"name":"office"}', '{}', '["office"]', '[]', 'true') {
    my ($response, $issued) = login_with_body(qq/{"token_acl":$value}/);

    is $response->status, 400, "$value is a bad request";
    like from_json($response->content)->{error}, qr/token_acl must be a string/,
      'and the reply says what to send';
    is $issued, undef, 'and no token is issued';
    is_deeply [ grep { exists $_->{token_acl} } @{ $user->{updates} } ], [],
      'and the value is not stored';
  }
};

subtest 'login__token_acl_is_a_string__is_stored_as_sent' => sub {
  my ($response, $issued) = login_with_body('{"token_acl":"office"}');

  is $response->status, 200, 'the login succeeds';
  is $issued->{token_acl}, 'office', 'the name is stored';
  my $reply = from_json($response->content);
  is $reply->{token_acl}, 'office', 'and returned';
  is $reply->{api_key}, $issued->{token}, 'with the token';
};

subtest 'login__no_token_acl__leaves_the_stored_one_alone' => sub {
  foreach my $body ('{}', '{"token_acl":null}', '{"token_acl":""}', '{"token_acl":false}') {
    my ($response, $issued) = login_with_body($body);

    is $response->status, 200, "$body logs in";
    ok $issued->{token}, 'and a token is issued';
    ok !exists $issued->{token_acl}, 'without touching the ACL name';
  }
};

is $connects, 0, 'no request tried to open a database';

done_testing;
