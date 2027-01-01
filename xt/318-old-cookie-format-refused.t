#!/usr/bin/env perl

# Session cookies in the older format are refused.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; $ENV{HARNESS_ACTIVE} = 1; }

# the web app loads without a database, and must not find a real one here
use DBI;
BEGIN { no warnings 'redefine'; *DBI::connect = sub { die "no database in this test\n" }; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':script';
use Crypt::CBC;
use MIME::Base64 'encode_base64';
use Session::Storage::Secure;
use Storable 'nfreeze';
use String::CRC32 'crc32';

my $key = setting('session_cookie_key');
ok $key, 'the app has a key to test with';

sub old_format {
  my $frozen = nfreeze(shift);
  my $value = encode_base64(
    Crypt::CBC->new(-key => $key, -cipher => 'Rijndael')
      ->encrypt(pack 'La*', crc32($frozen), $frozen), '');
  $value =~ tr{=+/}{_*-};
  return $value;
}

sub user_in {
  my $session = Dancer::Session::Cookie->retrieve(shift);
  return ($session ? $session->{logged_in_user} : undef);
}

my %session = (id => 'x', logged_in_user => 'admin');

is user_in(old_format(bless {%session}, 'Dancer::Session::Cookie')), undef,
  'retrieve__old_format_with_the_right_key__is_refused';

is user_in(Session::Storage::Secure->new(secret_key => $key)->encode({%session})), 'admin',
  'retrieve__current_format__is_accepted';

done_testing;
