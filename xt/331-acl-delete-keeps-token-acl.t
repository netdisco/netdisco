#!/usr/bin/env perl

use strict;
use warnings;

# An API token can be limited to the addresses of a named ACL (token_acl). A
# token whose ACL no longer exists is refused, so deleting an ACL in the ACL
# Manager leaves the name on its users: their tokens stop working until the
# admin picks another ACL or None for them. An ACL made again under that name
# starts with a rule that matches no address, so the tokens stay refused until
# the admin writes its rules; so does one whose last rule is removed.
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
sub create     { push @writes, [ $_[0]->{name}, 'create', $_[1] ]; return $_[0] }
sub left_acl   { return FakeResultSet->new('left') }
sub right_acl  { return FakeResultSet->new('right') }
our $holders = 0;
sub count      { return ($_[0]->{name} eq 'User' ? $holders : 0) }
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
*App::Netdisco::Util::ManagedConfig::schema                      = sub { return FakeSchema->new };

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

sub first_rule_of_new_acl {
  my ($type, $holders, $tenant) = @_;
  @writes = ();
  local $FakeResultSet::holders = $holders;
  my $added = dancer_response(POST => ($tenant ? "/t/$tenant" : '') . '/ajax/control/admin/aclmanager/add', {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { acl_name => 'office', acl_type => $type },
  });
  return [ $added->status, map { [ $_->[0], @{ $_->[2]->{rules} } ] } grep { $_->[1] eq 'update' } @writes ];
}

is_deeply first_rule_of_new_acl('host', 0), [ 200, ['left', 'group:__ANY__'] ],
  'aclManagerAdd__name_no_token_is_limited_to__starts_with_any_address';
is_deeply first_rule_of_new_acl('host', 1), [ 200, ['left', '!group:__ANY__'] ],
  'aclManagerAdd__name_a_token_is_limited_to__starts_with_no_address';
is_deeply first_rule_of_new_acl('host_host', 2), [ 200, ['left', '!group:__ANY__'], ['right', 'group:__ANY__'] ],
  'aclManagerAdd__host_host_under_a_held_name__starts_with_no_address_on_the_left';

# tokens are checked against the ACLs of the default tenant only
set tenant_tags => ['lab'];
is_deeply first_rule_of_new_acl('host', 1, 'lab'), [ 200, ['left', 'group:__ANY__'] ],
  'aclManagerAdd__held_name_in_another_tenant__starts_with_any_address';

use App::Netdisco::Util::Permission 'check_acl';
use NetAddr::IP::Lite;
ok !check_acl(NetAddr::IP::Lite->new('192.0.2.1'), ['!group:__ANY__']),
  'bareAclRule__rule_for_a_held_name__matches_no_address';

# The ACL Editor: the row of a ruleset is named "hq", and a token is limited to
# "hq". A page loaded before a rename still sends the older name, "office".
{ package EditorRows;
  our @ISA = ('FakeResultSet');
  sub search   { return bless { %{ $_[0] }, cond => $_[1] }, ref $_[0] }
  sub acl_name { return 'hq' }
  # the only ACL is "hq"
  sub find {
    my ($self, $key) = @_;
    return undef if $self->{name} eq 'AccessControlListName' and $key->{acl_name} ne 'hq';
    return $self;
  }
  sub left_acl_id  { return 1 }
  sub right_acl_id { return 2 }
  sub left_acl  { return EditorRows->new('left') }
  sub right_acl { return EditorRows->new('right') }
  sub count {
    my $cond = $_[0]->{cond} || {};
    return (($_[0]->{name} eq 'User' and ($cond->{token_acl} // '') eq 'hq') ? 1 : 0);
  }
  package EditorSchema;
  sub new       { return bless {}, $_[0] }
  sub resultset { return EditorRows->new($_[1]) }
  sub txn_do    { return $_[1]->() }
}

sub editor_writes {
  my ($route, %params) = @_;
  local *App::Netdisco::Web::Plugin::AdminTask::ACLEditor::acl_txn_do = sub { return $_[0]->() };
  local *App::Netdisco::Web::Plugin::AdminTask::ACLEditor::schema     = sub { return EditorSchema->new };
  local *App::Netdisco::Util::ManagedConfig::schema                   = sub { return EditorSchema->new };
  @writes = ();
  my $res = dancer_response(POST => "/ajax/control/admin/acleditor/$route", {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { id => 7, %params },
  });
  return [ $res->status,
    map { [ $_->[0], $_->[1], ($_->[2]->{rules} ? @{ $_->[2]->{rules} } : ($_->[2]->{acl_name} // ())) ] }
    grep { $_->[1] ne 'delete' } @writes ];
}

is_deeply editor_writes('update', acl_name => 'hq'),
  [ 200, ['AccessControlList', 'update', '!group:__ANY__'], ['AccessControlList', 'update'] ],
  'aclEditorUpdate__last_rule_removed_from_a_held_acl__leaves_no_address';
is_deeply editor_writes('update', acl_name => 'office'),
  [ 200, ['AccessControlList', 'update', '!group:__ANY__'], ['AccessControlList', 'update'] ],
  'aclEditorUpdate__page_sends_the_name_before_a_rename__goes_by_the_name_on_the_row';
is_deeply editor_writes('add', acl_name => 'office', left_rule => '192.0.2.0/24'), [ 400 ],
  'aclEditorAdd__page_sends_a_name_that_no_acl_has__writes_nothing';
is editor_writes('add', acl_name => 'hq', left_rule => '192.0.2.0/24')->[0], 200,
  'aclEditorAdd__name_of_an_acl__is_accepted';
is_deeply editor_writes('delete', acl_name => 'office'),
  [ 200, ['AccessControlListMap', 'create', 'hq'], ['left', 'update', '!group:__ANY__'] ],
  'aclEditorDelete__page_sends_the_name_before_a_rename__restores_the_acl_of_the_row';

done_testing;
