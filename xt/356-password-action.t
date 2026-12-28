#!/usr/bin/env perl

# netdisco-do password -e USER gives a user a new random password. With
# -p admin it makes the user, as an admin, if there is none of that name: the
# way to get the first login of an install. Without it an unknown name is
# refused, so that a mistyped name makes no administrator. A user who logs in
# with LDAP, RADIUS or TACACS+ is refused, as that login never reads the
# stored password. The password is shown to
# whoever runs the command, so a queued job, whose result is kept in the job
# log, is refused.
#
# The users table is faked. The hash is checked with the plugin the login uses.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use App::Netdisco;
use Dancer qw/:script !pass/;
use Dancer::Plugin::Passphrase;
use Digest::MD5 ();

use App::Netdisco::Backend::Job;
use App::Netdisco::Worker::Plugin::Password;
use App::Netdisco::Util::JobAction 'action_is_refused';

{ package FakeUserRow;
  sub new { my ($class, %columns) = @_; return bless { stored => 0, columns => {%columns} }, $class }
  sub in_storage { $_[0]->{stored} }
  sub username { $_[0]->{columns}->{username} }
  sub ldap { $_[0]->{columns}->{ldap} } sub radius { $_[0]->{columns}->{radius} }
  sub tacacs { $_[0]->{columns}->{tacacs} }
  sub admin { $_[0]->{columns}->{admin} } sub token_auth_only { $_[0]->{columns}->{token_auth_only} }
  sub set_columns { my ($self, $new) = @_; $self->{columns}->{$_} = $new->{$_} for keys %$new; return $self }
  sub set_column { $_[0]->{columns}->{ $_[1] } = $_[2]; return $_[2] }
  sub update_or_insert { $_[0]->{stored} = 1; return $_[0] }
}

sub stored_user { my $user = FakeUserRow->new(@_); $user->{stored} = 1; return $user }
sub set_password { App::Netdisco::Worker::Plugin::Password::set_random_password(@_) }
sub why_not { App::Netdisco::Worker::Plugin::Password::why_not_this_user(@_) }

my $new = FakeUserRow->new(username => 'admin');
my $password = set_password($new);
my $columns = $new->{columns};
ok $new->in_storage, 'setRandomPassword__new_user__stores_the_user';
like $password, qr/^[0-9a-f]{24}$/, 'setRandomPassword__new_user__returns_a_password';
is_deeply [ map { ${ $columns->{$_} } } qw/admin port_control/ ], ['true', 'true'],
  'setRandomPassword__new_user__makes_an_admin';
ok passphrase($password)->matches($columns->{password}),
  'setRandomPassword__new_user__stores_a_hash_the_login_accepts';
unlike $columns->{password}, qr/\Q$password\E/, 'setRandomPassword__new_user__does_not_store_the_password';

my $reader = stored_user(username => 'reader', admin => \'false', password => 'old');
my $second = set_password($reader);
is ${ $reader->{columns}->{admin} }, 'false', 'setRandomPassword__existing_user__keeps_the_roles';
ok passphrase($second)->matches($reader->{columns}->{password}),
  'setRandomPassword__existing_user__stores_the_new_hash';
isnt $second, $password, 'setRandomPassword__second_call__returns_another_password';

# a new password ends the API token, as it does in the web interface
my $holder = stored_user(username => 'holder', password => 'old', token => 'abc', token_from => 1,
  token_no_expire => \'true', token_acl => 'office');
set_password($holder);
is_deeply [ @{ $holder->{columns} }{qw/token token_from/}, ${ $holder->{columns}->{token_no_expire} } ],
  [undef, undef, 'false'], 'setRandomPassword__existing_user_with_a_token__ends_the_token';
is $holder->{columns}->{token_acl}, 'office', 'setRandomPassword__existing_user_with_a_token__keeps_its_ACL_name';
ok !exists $new->{columns}->{token}, 'setRandomPassword__new_user__sets_no_token_columns';

{
  my $before = setting('safe_password_store');
  set safe_password_store => 0;
  my $legacy = stored_user(username => 'legacy');
  my $weak = set_password($legacy);
  is $legacy->{columns}->{password}, Digest::MD5::md5_hex($weak),
    'setRandomPassword__safe_password_store_off__stores_what_that_login_accepts';
  set safe_password_store => $before;
}

like why_not(FakeUserRow->new(username => 'jsmtih'), 0), qr/no user %s.*-p admin/,
  'whyNotThisUser__unknown_name__is_refused_and_names_the_option';
is why_not(FakeUserRow->new(username => 'admin'), 1), undef,
  'whyNotThisUser__unknown_name_with_the_admin_option__is_accepted';
is why_not(stored_user(username => 'reader'), 0), undef,
  'whyNotThisUser__existing_user__is_accepted';
foreach my $method (qw/ldap radius tacacs/) {
  like why_not(stored_user(username => 'remote', $method => 1), $_), qr/logs in with \U$method\E/,
    "whyNotThisUser__user_who_logs_in_with_${method}__is_refused" for 0, 1;
}
like why_not(stored_user(username => 'remote', tacacs => 1), 0), qr/TACACS\+/,
  'whyNotThisUser__tacacs_user__names_the_method_in_full';

like why_not(stored_user(username => 'svc', token_auth_only => 1), $_), qr/Permanent Token/,
  'whyNotThisUser__user_with_a_permanent_token_only__is_refused' for 0, 1;
like why_not(stored_user(username => 'reader', admin => 0), 1), qr/not an administrator.*only makes a new user/,
  'whyNotThisUser__admin_option_for_an_existing_user_who_is_not_one__is_refused';
is why_not(stored_user(username => 'admin', admin => 1), 1), undef,
  'whyNotThisUser__admin_option_for_an_existing_admin__is_accepted';

# the user is looked up by the exact name first, then without regard to case
{ package FakeUsers;
  my %stored = (admin => 'admin', Reader => 'Reader', reader => 'reader');
  sub new { return bless { found => undef }, shift }
  sub resultset { return $_[0] }
  sub find { return $stored{ $_[1]->{username} } ? main::stored_user(username => $_[1]->{username}) : undef }
  sub search { my ($name) = grep { lc eq lc ${ $_[1] }->[1] } sort keys %stored;
               return bless { found => ($name ? main::stored_user(username => $name) : undef) }, 'FakeUsers' }
  sub first { return $_[0]->{found} }
  sub new_result { return FakeUserRow->new(%{ $_[1] }) }
}
{
  no warnings 'redefine';
  *App::Netdisco::Worker::Plugin::Password::schema = sub { return FakeUsers->new };
}
sub find_user { App::Netdisco::Worker::Plugin::Password::find_user(@_) }

is find_user('reader')->{columns}->{username}, 'reader', 'findUser__exact_name__is_that_user';
is find_user('ADMIN')->{columns}->{username}, 'admin', 'findUser__name_in_another_case__is_the_stored_user';
ok find_user('ADMIN')->in_storage, 'findUser__name_in_another_case__is_not_a_new_user';
ok !find_user('nobody')->in_storage, 'findUser__unknown_name__is_a_new_user';

ok action_is_refused('password'), 'actionIsRefused__password__is_refused_to_the_web_and_api';

sub why_refused { App::Netdisco::Worker::Plugin::Password::why_refused(
  App::Netdisco::Backend::Job->new({ action => 'password', @_ })) }

is why_refused(subaction => 'admin'), undef, 'whyRefused__run_by_netdisco_do__is_not_refused';
like why_refused(), qr/Missing user/, 'whyRefused__no_user_named__is_refused';
like why_refused(subaction => 'admin', job => 12), qr/netdisco-do/, 'whyRefused__a_queued_job__is_refused';

done_testing;
