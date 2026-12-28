#!/usr/bin/env perl

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

# Readers reload ACL Manager roles and groups only when the acl counter moves,
# so every ACL write route must run its writes inside acl_txn_do, which bumps
# the counter in the same transaction. A route that kept a bare txn_do would
# change the ACLs and leave every other process serving the old ones.
#
# acl_txn_do is replaced in each plugin's package by a recorder that does not
# run the block, so the test needs no database and pins only the route's use
# of the wrapper (the wrapper itself is covered by xt/219).
#
# The ACL Manager also refuses a host ACL named like a shipped __NAME__ group
# or a synthesized one: an ACL named __ANY__ replaced the shipped group with a
# reference to itself, and check_acl never returned (the loader's side is in
# xt/220).

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco::Util::ManagedConfig 'acl_txn_do';
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

# only the User updates (delete runs them in a transaction of their own) and
# the name-exists check of ACLManager add run outside the wrapper
package FakeSchema;
sub new       { return bless {}, $_[0] }
sub resultset { return $_[0] }
sub search    { return $_[0] }
sub update    { return 1 }
sub count     { return 0 }
sub get_column { return $_[0] }
sub all       { return () }
sub txn_do    { return $_[1]->() }

package main;

my $calls = 0;

no warnings 'redefine';
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub {
  return FakeUser->new($_[1]);
};
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
*Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? ('admin') : ['admin'] };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::acl_txn_do = sub { ++$calls; return };
*App::Netdisco::Web::Plugin::AdminTask::ACLEditor::acl_txn_do  = sub { ++$calls; return };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::schema     = sub { return FakeSchema->new };
# bare_acl_rule asks whether a token is limited to the ACL
*App::Netdisco::Util::ManagedConfig::schema                    = sub { return FakeSchema->new };

set trust_x_remote_user => 1;
# X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
$ENV{REMOTE_ADDR} = '127.0.0.1';

# Dancer::Handler resets the cookie jar at the start of every request and
# Dancer::Test does not, so without this one request's session would
# authenticate the next.
sub send_route {
  my ($method, $path, %params) = @_;
  $calls = 0;
  Dancer::Cookies->init;
  # the ACLManager routes are ajax routes; Dancer::Test drops a dashed header
  # name (see xt/57), so the XHR marker goes in the environment
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  return dancer_response($method => $path, {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { %params },
  });
}

my $res;

$res = send_route(POST => '/ajax/control/admin/aclmanager/add',
  acl_name => 'example', acl_type => 'host');
is $res->status, 200, 'aclRoutes__aclmanager_add__is_accepted';
is $calls, 1, 'aclRoutes__aclmanager_add__writes_inside_acl_txn_do';

$res = send_route(POST => '/ajax/control/admin/aclmanager/delete',
  acl_name => 'example');
is $res->status, 200, 'aclRoutes__aclmanager_delete__is_accepted';
is $calls, 1, 'aclRoutes__aclmanager_delete__writes_inside_acl_txn_do';

$res = send_route(POST => '/ajax/control/admin/aclmanager/update',
  acl_name => 'renamed', 'old-acl_name' => 'example', acl_type => 'host');
is $res->status, 200, 'aclRoutes__aclmanager_update__is_accepted';
is $calls, 1, 'aclRoutes__aclmanager_update__writes_inside_acl_txn_do';

$res = send_route(POST => '/ajax/control/admin/acleditor/add',
  acl_name => 'example', left_rule => '192.0.2.0/24');
is $res->status, 200, 'aclRoutes__acleditor_add__is_accepted';
is $calls, 1, 'aclRoutes__acleditor_add__writes_inside_acl_txn_do';

$res = send_route(POST => '/ajax/control/admin/acleditor/delete',
  id => 1, acl_name => 'example');
is $res->status, 200, 'aclRoutes__acleditor_delete__is_accepted';
is $calls, 1, 'aclRoutes__acleditor_delete__writes_inside_acl_txn_do';

$res = send_route(POST => '/ajax/control/admin/acleditor/update',
  id => 1, acl_name => 'example');
is $res->status, 200, 'aclRoutes__acleditor_update__is_accepted';
is $calls, 1, 'aclRoutes__acleditor_update__writes_inside_acl_txn_do';

foreach my $name (qw/__ANY__ __LOCAL_ADDRESSES__ synthesized_group_netdisco_1/) {
  $res = send_route(POST => '/ajax/control/admin/aclmanager/add',
    acl_name => $name, acl_type => 'host');
  is $res->status, 400, "aclRoutes__aclmanager_add__refuses_a_host_acl_named_$name";
  is $calls, 0, "aclRoutes__aclmanager_add__writes_nothing_for_$name";

  # renaming, or turning a role into a host ACL, can reach the name too
  $res = send_route(POST => '/ajax/control/admin/aclmanager/update',
    acl_name => $name, 'old-acl_name' => 'example', acl_type => 'host');
  is $res->status, 400, "aclRoutes__aclmanager_update__refuses_a_host_acl_named_$name";
  is $calls, 0, "aclRoutes__aclmanager_update__writes_nothing_for_$name";
}

# a role touches no group, so its name is free
$res = send_route(POST => '/ajax/control/admin/aclmanager/add',
  acl_name => '__ANY__', acl_type => 'host_port');
is $res->status, 200, 'aclRoutes__aclmanager_add__accepts_a_role_named___ANY__';

# the ACL Editor routes answer XHR only
foreach my $action (qw/add delete update/) {
  $calls = 0;
  Dancer::Cookies->init;
  $res = dancer_response(POST => "/ajax/control/admin/acleditor/$action", {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { id => 1, acl_name => 'example', left_rule => '192.0.2.0/24' },
  });
  is $res->status, 400, "aclRoutes__acleditor_${action}_without_xhr__is_refused";
  is $calls, 0, "aclRoutes__acleditor_${action}_without_xhr__writes_nothing";
}

done_testing;
