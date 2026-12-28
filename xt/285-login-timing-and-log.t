#!/usr/bin/env perl

# A failed login does the same work for every username, and the user log stores
# text of a limited length. Passwords may have any Unicode character.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web::AuthN;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Util::Web 'password_octets';
use Dancer qw/setting/;
use Dancer::Plugin::Passphrase;

my $lookup = \&App::Netdisco::Web::Auth::Provider::DBIC::get_user_details;
my $PROVIDER = 'App::Netdisco::Web::Auth::Provider::DBIC';
my $checks = 0;
our $user;
{
  no warnings qw/redefine once/;
  *App::Netdisco::Web::Auth::Provider::DBIC::realm_settings   = sub { return {} };
  *App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return $user };
  my $matches = \&Dancer::Plugin::Passphrase::matches;
  *Dancer::Plugin::Passphrase::matches = sub { ++$checks; goto $matches };
}
{ package FakeUser;
  sub new { my ($class, %is) = @_; return bless {%is}, $class }
  sub password { $_[0]->{password} } sub username { 'someone' } sub in_storage { 1 }
  sub ldap { 0 } sub radius { 0 } sub tacacs { 0 } sub update { }
}
sub login { $checks = 0; return ($PROVIDER->authenticate_user('someone', shift) ? 1 : 0) }

# the cheapest hash, as only the number of checks matters here
setting('plugins')->{Passphrase} = { default => 'Bcrypt', Bcrypt => { cost => 4 } };
setting('safe_password_store' => 1);
my $wide = "p\x{151}ss";
my $latin = "p\x{E9}ss";

$user = undef;
is login('secret'), 0, 'authenticateUser__unknown_user__is_refused';
is $checks, 1, 'authenticateUser__unknown_user__checks_a_password_once';
is login($wide), 0, 'authenticateUser__unknown_user_with_a_wide_password__is_refused';

$user = FakeUser->new(password => passphrase('secret')->generate . '');
is login('wrong'), 0, 'authenticateUser__wrong_password__is_refused';
is $checks, 1, 'authenticateUser__wrong_password__checks_a_password_once';
is login('secret'), 1, 'authenticateUser__right_password__is_accepted';
is eval { login($wide) }, 0, 'authenticateUser__wide_password__is_refused_without_an_error';

foreach my $stored (undef, 'd41d8cd98f00b204e9800998ecf8427e') {
  $user = FakeUser->new(password => $stored);
  is login('wrong'), 0, 'authenticateUser__no_bcrypt_hash_stored__is_refused';
  is $checks, 1, 'authenticateUser__no_bcrypt_hash_stored__checks_a_password_once';
}
foreach my $empty (undef, '', '0') {
  is login($empty), 0, 'authenticateUser__empty_password__is_refused';
  my $known = $checks;
  { local $user = undef; login($empty) }
  is $checks, $known, 'authenticateUser__empty_password__costs_the_same_for_an_unknown_user';
}

$user = FakeUser->new(password => passphrase($latin)->generate . '');
is login($latin), 1, 'authenticateUser__latin1_password_already_stored__still_works';
$user = FakeUser->new(password => passphrase(password_octets($wide))->generate . '');
is login($wide), 1, 'authenticateUser__wide_password_stored__is_accepted';

is App::Netdisco::Web::AuthN::_loggable("a\0b\nc" . 'x' x 100, 5), 'abcxx',
  'loggable__control_characters_and_a_long_text__are_cut';
is App::Netdisco::Web::AuthN::_loggable(undef, 5), undef, 'loggable__undef__stays_undef';

# the table answers as ILIKE does, and as the driver does with a null character
{ package FakeUsers;
  our @names;
  sub resultset { $_[0] }
  sub search {
    my (undef, $where) = @_;
    # several values are one comparison for each
    my $likes = (values %$where)[0]->{-ilike};
    my @regexes = map {
      (my $like = $_) =~ s/\0.*//s;
      join '', map { m/^\\(.)/s ? quotemeta $1 : $_ eq '_' ? '.' : $_ eq '%' ? '.*' : quotemeta }
               $like =~ m/(\\.|.)/gs;
    } (ref $likes ? @$likes : $likes);
    return bless { found => [ grep { my $name = $_; grep { $name =~ m/\A$_\z/i } @regexes } @names ] }, 'FakeUsers';
  }
  sub all { return map { bless { name => $_ }, 'FakeRow' } @{ $_[0]->{found} } }
  sub new_result { return bless { name => '(pseudo)' }, 'FakeRow' }
}
{ package FakeRow; sub get_column { $_[0]->{name} } }
{
  no warnings qw/redefine once/;
  *App::Netdisco::Web::Auth::Provider::DBIC::schema = sub { return bless {}, 'FakeUsers' };
  @FakeUsers::names = ('aXb', 'a_b', 'Carol', 'carol', 'Dave', 'w%');
}
my %signs_in_as = ('a_b' => 'a_b', 'A_B' => 'a_b', 'axb' => 'aXb', 'Carol' => 'Carol', 'carol' => 'carol',
  'CAROL' => undef, 'dave' => 'Dave', 'w_' => undef, 'w%' => 'w%', '%' => undef, "Dave\0x" => undef);
foreach my $name (sort keys %signs_in_as) {
  my $row = $lookup->($PROVIDER, $name);
  is +($row ? $row->get_column('username') : undef), $signs_in_as{$name},
    'getUserDetails__' . ($name =~ s/\0/(null)/r) . '__finds_the_right_user';
}

# a name that is not text finds no user
foreach my $list (['Dave'], ['Bob', 'Dave'], { Dave => 1 }) {
  is $lookup->($PROVIDER, $list), undef, 'getUserDetails__name_that_is_not_text__finds_no_user';
  local $user = undef;
  is $PROVIDER->authenticate_user($list, 'secret'), undef,
    'authenticateUser__name_that_is_not_text__is_refused';
}
{
  setting('no_auth' => 1);
  is $lookup->($PROVIDER, ['Dave']), undef, 'getUserDetails__list_with_no_auth__makes_no_pseudo_user';
  setting('no_auth' => 0);
}

# RADIUS is asked only when a server is set
{
  no warnings qw/once redefine/;
  my $asked = 0;
  local *Authen::Radius::new = sub { $asked++; die "no RADIUS server in this test\n" };
  my $before = setting('radius');

  foreach my $unset ({}, { server => [] }, { server => '' }, 'off') {
    setting(radius => $unset);
    is eval { $PROVIDER->match_with_radius('secret', 'someone') }, undef,
      'matchWithRadius__no_server_set__matches_nobody';
  }
  is $asked, 0, 'matchWithRadius__no_server_set__asks_no_server';

  setting(radius => { server => ['192.0.2.9'], secret => 'example' });
  eval { $PROVIDER->match_with_radius('secret', 'someone') };
  is $asked, 1, 'matchWithRadius__server_set__asks_it';
  setting(radius => $before);
}

# login_failure_limits counts with numbers only
{
  no warnings qw/once redefine/;
  our $failures = 0;
  { package FakeUserLog;
    sub resultset { $_[0] } sub search { $_[0] } sub get_column { $_[0] }
    sub max { 0 } sub count { $main::failures } }
  local *App::Netdisco::Web::AuthN::schema = sub { return bless {}, 'FakeUserLog' };
  local *App::Netdisco::Web::AuthN::_login_address = sub { return ('192.0.2.1', 1) };
  my $limited = \&App::Netdisco::Web::AuthN::login_is_limited;
  my $before = setting('login_failure_limits');

  foreach my $plain ('off', 5, [5]) {
    setting(login_failure_limits => $plain);
    is eval { $limited->('someone') }, 0, 'loginIsLimited__setting_is_not_a_dictionary__limits_nobody';
  }

  setting(login_failure_limits => { minutes => 15, per_address => 'off', per_account => 'no' });
  is eval { $limited->('someone') }, 0, 'loginIsLimited__limit_is_a_word__limits_nobody';

  $failures = 3;
  setting(login_failure_limits => { minutes => 15, per_address => 3 });
  is eval { $limited->('someone') }, 1, 'loginIsLimited__failures_reach_the_limit__limits';
  setting(login_failure_limits => $before);
}

done_testing;
