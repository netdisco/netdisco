#!/usr/bin/env perl

use strict;
use warnings;

# An API token can be limited to the addresses of a named ACL (token_acl).
# User Management lists the host ACLs of the tenant being viewed, so the name
# a user holds may not be among them, or there may be no list at all. Saving
# the row must then keep the name, and only an explicit None removes it. A
# rename of the ACL in the default tenant, where tokens are checked, is
# followed by the users that name it.
#
# The name can outlast its ACL, and the token is then refused: the row of any
# user that holds a name can change it, and an ACL is not renamed onto a name
# that users still hold.
#
# The real routes and template run. The database is faked: it serves the rows
# given here and records the writes it is sent.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

my (@writes, @host_acls, %stored); # writes: [ result set, search, update ]
my %holders; # token_acl name => user names

package FakeUser;
sub new      { return bless { username => $_[1] }, $_[0] }
sub username { return $_[0]->{username} }

package FakeResultSet;
sub new    { return bless { name => $_[1] }, $_[0] }
sub search { my $self = shift; return bless { %$self, search => $_[0] }, ref $self }
sub hri    { return $_[0] }
sub all    { return ({ %stored }) }
sub find   { return $_[0] }
sub update { push @writes, [ @{ $_[0] }{qw/name search/}, $_[1] ]; return 1 }
sub host_acl_names  { return @host_acls }
sub get_column { return bless { %{ $_[0] } }, 'FakeColumn' }
sub right_acls      { return () }
sub token_auth_only { return $stored{token_auth_only} }
sub ldap   { return 0 }
sub radius { return 0 }
sub tacacs { return 0 }

package FakeColumn;
sub all {
  my $search = $_[0]->{search};
  return () unless ref $search eq 'HASH' and defined $search->{token_acl};
  return @{ $holders{ $search->{token_acl} } || [] };
}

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
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::acl_txn_do = sub { return $_[0]->() };
*App::Netdisco::Web::Plugin::AdminTask::ACLManager::schema     = sub { return FakeSchema->new };
*App::Netdisco::Web::Plugin::AdminTask::Users::schema          = sub { return FakeSchema->new };

set trust_x_remote_user => 1;
set tenant_tags => ['lab'];
# X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
$ENV{REMOTE_ADDR} = '127.0.0.1';

sub send_route {
  my ($method, $path, %params) = @_;
  @writes = ();
  Dancer::Cookies->init; # Dancer::Test keeps the cookie jar between requests
  # Dancer::Test drops a dashed header name (see xt/57), so the XHR marker
  # goes in the environment
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  return dancer_response($method => $path, {
    headers => [ 'X-REMOTE_USER' => 'someone' ],
    params  => { %params },
  });
}

# the update the row of a token user sends, with the token_acl field as given
sub saved_fields {
  %stored = (username => 'svc', token_auth_only => 1, token_acl => 'office');
  my $res = send_route(POST => '/ajax/control/admin/users/update',
    username => 'svc', auth_method => 'permanent_token', @_);
  is $res->status, 200, 'the save answers';
  is scalar @writes, 1, 'with one write';
  return $writes[0]->[2];
}

subtest 'usersUpdate__token_acl_field_is_absent__keeps_the_stored_name' => sub {
  ok !exists saved_fields()->{token_acl}, 'token_acl is not written';
};

subtest 'usersUpdate__token_acl_is_none__removes_the_name' => sub {
  my $fields = saved_fields(token_acl => '');
  ok exists $fields->{token_acl}, 'token_acl is written';
  is $fields->{token_acl}, undef, 'as none';
};

subtest 'usersUpdate__token_acl_names_an_acl__stores_it' => sub {
  is saved_fields(token_acl => 'lab')->{token_acl}, 'lab', 'the name is written';
};

# the same for a user with a password, who got a token at login
sub saved_fields_of_password_user {
  %stored = (username => 'pat', token_auth_only => 0, token_acl => 'office');
  my $res = send_route(POST => '/ajax/control/admin/users/update',
    username => 'pat', auth_method => '', @_);
  is $res->status, 200, 'the save answers';
  is scalar @writes, 1, 'with one write';
  return $writes[0]->[2];
}

subtest 'usersUpdate__password_user_and_token_acl_field_is_absent__keeps_the_stored_name' => sub {
  ok !exists saved_fields_of_password_user()->{token_acl}, 'token_acl is not written';
};

subtest 'usersUpdate__password_user_and_token_acl_is_none__removes_the_name_and_keeps_the_token' => sub {
  my $fields = saved_fields_of_password_user(token_acl => '');
  ok exists $fields->{token_acl}, 'token_acl is written';
  is $fields->{token_acl}, undef, 'as none';
  ok !exists $fields->{token}, 'and the token is left as it is';
};

subtest 'usersUpdate__password_user_and_token_acl_names_an_acl__stores_it' => sub {
  is saved_fields_of_password_user(token_acl => 'lab')->{token_acl}, 'lab', 'the name is written';
};

subtest 'usersUpdate__password_user_gets_new_password_with_token_acl__ends_token_and_stores_the_name' => sub {
  my $fields = saved_fields_of_password_user(token_acl => 'lab', password => 'a-new-password');
  ok exists $fields->{token} && !defined $fields->{token}, 'the token is ended';
  is $fields->{token_acl}, 'lab', 'and the next token is limited to the ACL sent';
};

subtest 'usersUpdate__password_user_gets_new_password_and_no_field__ends_token_and_keeps_the_name' => sub {
  my $fields = saved_fields_of_password_user(password => 'a-new-password');
  ok exists $fields->{token} && !defined $fields->{token}, 'the token is ended';
  ok !exists $fields->{token_acl}, 'and the stored name is left as it is';
};

# whether the token_acl select of the row can be changed
sub row_select_is_enabled {
  my %user = @_;
  %stored = (username => 'pat', %user);
  @host_acls = ('lab');
  my $res = send_route(GET => '/ajax/content/admin/users');
  my ($tag) = ($res->content =~ m{(<select\b[^>]*\bdata-form="update"[^>]*\bname="token_acl"[^>]*>)}s);
  return undef unless defined $tag;
  return [ ($tag =~ m/\bdisabled\b/ ? 0 : 1), ($tag =~ m/\bdata-nd-held\b/ ? 1 : 0) ];
}

subtest 'usersPage__password_user_holds_a_name__can_change_it' => sub {
  is_deeply row_select_is_enabled(token_auth_only => 0, token_acl => 'office'), [1, 1],
    'the select is enabled, and marked so that the script leaves it';
};

subtest 'usersPage__password_user_holds_no_name__cannot_set_one' => sub {
  is_deeply row_select_is_enabled(token_auth_only => 0, token_acl => undef), [0, 0],
    'the select is disabled, as before';
};

subtest 'usersPage__token_user_holds_a_name__is_marked_as_held' => sub {
  is_deeply row_select_is_enabled(token_auth_only => 1, token_acl => 'office'), [1, 1],
    'the select is enabled, and the script leaves it when the method changes';
};

subtest 'usersPage__token_user__can_change_it' => sub {
  is_deeply row_select_is_enabled(token_auth_only => 1, token_acl => undef), [1, 0],
    'the select is enabled, as before';
};

# the options of the token_acl select in the row, as [ value, selected ]
sub row_options {
  my ($held, @listed) = @_;
  %stored = (username => 'svc', token_auth_only => 1, token_acl => $held);
  @host_acls = @listed;
  my $res = send_route(GET => '/ajax/content/admin/users');
  is $res->status, 200, 'the page answers';
  my ($select) = ($res->content =~ m{<select\b[^>]*\bdata-form="update"[^>]*\bname="token_acl"[^>]*>(.*?)</select>}s);
  return [ map { [ $_->[1], ($_->[0] =~ m/\bselected\b/ ? 1 : 0) ] }
           map { [ m{^([^>]*)\bvalue="([^"]*)"} ] }
           (($select // '') =~ m{<option\b([^>]*>)}g) ];
}

subtest 'usersPage__held_name_is_listed__selects_it' => sub {
  is_deeply row_options('office', qw/lab office/),
    [ ['', 0], ['lab', 0], ['office', 1] ], 'the held ACL is the selected option';
};

subtest 'usersPage__held_name_is_not_listed__offers_and_selects_it' => sub {
  is_deeply row_options('office', qw/lab/),
    [ ['', 0], ['lab', 0], ['office', 1] ], 'the held name is added and selected';
};

subtest 'usersPage__held_name_and_no_host_acls__offers_and_selects_it' => sub {
  is_deeply row_options('office'),
    [ ['', 0], ['office', 1] ], 'the field is shown with the held name selected';
};

subtest 'usersPage__no_name_held__selects_none' => sub {
  is_deeply row_options(undef, qw/lab/), [ ['', 1], ['lab', 0] ], 'None is selected';
};

sub token_acl_renames {
  my $path = shift;
  %holders = ();
  my $res = send_route(POST => $path,
    acl_name => 'hq', 'old-acl_name' => 'office', acl_type => 'host');
  is $res->status, 200, 'the rename answers';
  is scalar(grep { $_->[0] eq 'User' and exists $_->[2]->{portctl_roles} } @writes), 1,
    'and renames the role of its users';
  return [ map { [ $_->[1], $_->[2] ] }
           grep { $_->[0] eq 'User' and exists $_->[2]->{token_acl} } @writes ];
}

subtest 'aclManagerUpdate__acl_is_renamed__renames_token_acl_of_its_users' => sub {
  is_deeply token_acl_renames('/ajax/control/admin/aclmanager/update'),
    [ [ { token_acl => 'office' }, { token_acl => 'hq' } ] ],
    'users naming the old ACL are given the new name';
};

# tokens are checked against the ACLs of the default tenant only
subtest 'aclManagerUpdate__acl_of_another_tenant_is_renamed__leaves_token_acl' => sub {
  is_deeply token_acl_renames('/t/lab/ajax/control/admin/aclmanager/update'), [],
    'no user has token_acl changed';
};

subtest 'aclManagerUpdate__renamed_onto_a_name_users_hold__is_refused_and_names_them' => sub {
  %holders = (hq => [qw/svc pat/]);
  my $res = send_route(POST => '/ajax/control/admin/aclmanager/update',
    acl_name => 'hq', 'old-acl_name' => 'office', acl_type => 'host');
  is $res->status, 409, 'the rename is refused';
  like $res->content, qr/\bpat, svc\b/, 'the answer names the users';
  like $res->content, qr/User Management/, 'and says where to change them';
  is_deeply \@writes, [], 'nothing is written';
};

subtest 'aclManagerUpdate__saved_under_its_own_name_that_users_hold__is_written' => sub {
  %holders = (office => ['svc']);
  my $res = send_route(POST => '/ajax/control/admin/aclmanager/update',
    acl_name => 'office', 'old-acl_name' => 'office', acl_type => 'host');
  is $res->status, 200, 'the save answers';
  ok scalar @writes, 'and writes';
};

# tokens are not checked against the ACLs of another tenant
subtest 'aclManagerUpdate__renamed_in_another_tenant_onto_a_name_users_hold__is_written' => sub {
  %holders = (hq => ['svc']);
  my $res = send_route(POST => '/t/lab/ajax/control/admin/aclmanager/update',
    acl_name => 'hq', 'old-acl_name' => 'office', acl_type => 'host');
  is $res->status, 200, 'the rename answers';
};

done_testing;
