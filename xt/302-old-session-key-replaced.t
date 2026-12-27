#!/usr/bin/env perl

# netdisco-deploy replaces a web session key in the older format, and leaves any other
# key alone.

use strict;
use warnings;

use Test::More 0.88;
use App::Netdisco::Util::Token qw/ensure_session_key is_old_session_key random_token/;
use Digest::MD5 'md5_hex';

is is_old_session_key(md5_hex('0.123456789')), 1, 'is_old_session_key__md5_of_random__is_true';
is is_old_session_key($_->[1]), 0, "is_old_session_key__$_->[0]__is_false" for
  ['new_key', random_token()], ['undef', undef], ['empty', ''],
  ['chosen_by_admin', 'a phrase of 32 characters, chosen'], ['test_key', 'this_is_for_testing_only'];

{ package FakeSessions;
  sub new { return bless { key => $_[1] }, $_[0] }
  sub find_or_create { my ($self, $row) = @_; $self->{id} = $row->{id}; $self->{key} //= $row->{a_session}; return $self }
  sub get_column { return $_[0]{key} }
  sub update { $_[0]{key} = $_[1]{a_session}; $_[0]{updates}++ }
}

my $empty = FakeSessions->new(undef);
is ensure_session_key($empty), 'kept', 'ensure_session_key__no_key__does_not_say_replaced';
like $empty->{key}, qr/^[0-9a-f]{64}$/, 'ensure_session_key__no_key__stores_a_strong_one';
is $empty->{id}, 'dancer_session_cookie_key', 'ensure_session_key__no_key__uses_the_id_that_the_web_app_reads';

my $older = FakeSessions->new(md5_hex('0.5'));
is ensure_session_key($older), 'replaced', 'ensure_session_key__older_key__says_replaced';
like $older->{key}, qr/^[0-9a-f]{64}$/, 'ensure_session_key__older_key__stores_a_new_one';
is ensure_session_key($older), 'kept', 'ensure_session_key__run_again__keeps_it';
is $older->{updates}, 1, 'ensure_session_key__run_again__does_not_write';

sub source { open my $fh, '<', $_[0] or die "$_[0]: $!"; local $/; return scalar <$fh> }
like source('bin/netdisco-deploy'), qr/ensure_session_key\(schema/, 'netdisco_deploy__source__uses_it';
like source('lib/App/Netdisco/Web.pm'),
  qr/^warning 'The key for web sessions is in an older format.*?is_old_session_key\(setting\('session_cookie_key'\)\);\nDancer::Session/ms,
  'web__startup__warns_of_an_older_key';

done_testing;
