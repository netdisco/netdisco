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
    (my $like = (values %$where)[0]->{-ilike}) =~ s/\0.*//s;
    my $regex = join '', map { m/^\\(.)/s ? quotemeta $1 : $_ eq '_' ? '.' : $_ eq '%' ? '.*' : quotemeta }
                         $like =~ m/(\\.|.)/gs;
    return bless { found => [ grep { m/\A$regex\z/i } @names ] }, 'FakeUsers';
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

done_testing;
