#!/usr/bin/env perl

use strict;
use warnings;

# An API token can be limited to the addresses of a named ACL (token_acl). A
# token whose ACL no longer exists is refused, so deleting an ACL in the ACL
# Manager leaves the name on its users: their tokens stop working until the
# admin picks another ACL or None for them. Recreating an ACL of that name
# limits them again.
#
# The real route runs. The database is a recorder of the writes it is sent.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

my @writes; # [ result set, method, argument ]

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

package FakeResultSet;
sub new        { return bless { name => $_[1] }, $_[0] }
sub search     { return $_[0] }
sub find       { return $_[0] }
sub left_acls  { return () }
sub right_acls { return () }
sub update     { push @writes, [ $_[0]->{name}, 'update', $_[1] ]; return 1 }
sub delete     { push @writes, [ $_[0]->{name}, 'delete' ]; return 1 }

package FakeSchema;
sub new       { return bless {}, $_[0] }
sub resultset { return FakeResultSet->new($_[1]) }
sub txn_do    { return $_[1]->() }

package main;

# after the use lines, as Dancer switches warnings back on when imported
no warnings qw/once redefine/; # the glob overrides below are deliberate

*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub {
  return FakeUser->new($_[1]);
};
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? ('admin') : ['admin'] };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::acl_txn_do   = sub { return $_[0]->() };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::yaml_setting = sub { return {} };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::schema       = sub { return FakeSchema->new };

set trust_x_remote_user => 1;
# X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
$ENV{REMOTE_ADDR} = '127.0.0.1';

Dancer::Cookies->init;
# Dancer::Test drops a dashed header name (see xt/57), so the XHR marker goes
# in the environment
local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
my $res = dancer_response(POST => '/ajax/control/admin/aclmanager/delete', {
  headers => [ 'X-REMOTE_USER' => 'someone' ],
  params  => { acl_name => 'office' },
});

subtest 'aclManagerDelete__acl_limits_a_token__leaves_token_acl_on_its_users' => sub {
  is $res->status, 200, 'delete answers';

  my @user_updates = map { $_->[2] } grep { $_->[0] eq 'User' and $_->[1] eq 'update' } @writes;
  is_deeply [ grep { exists $_->{token_acl} } @user_updates ], [],
    'no user has token_acl changed';
  is scalar(grep { exists $_->{portctl_roles} } @user_updates), 2,
    'the role is still removed from users';

  is_deeply [ map { $_->[0] } grep { $_->[1] eq 'delete' } @writes ],
    [qw/AccessControlListName AccessControlList AccessControlList AccessControlListMap/],
    'and the ACL is deleted';
};

done_testing;
