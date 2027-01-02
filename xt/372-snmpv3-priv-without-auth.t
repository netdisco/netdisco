#!/usr/bin/env perl

# SNMPv3 has no encryption without authentication, so a device_auth entry with
# priv but no auth is used with neither. The backend warns about it at startup.
# The entry keeps working, as some sites may rely on it.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::DeviceAuth qw/device_auth_warnings fixup_device_auth/;
use Dancer qw/:script !pass/;

config->{logger} = 'null';

my %auth = (auth => { pass => 'not-a-real-key-1', proto => 'SHA' });
my %priv = (priv => { pass => 'not-a-real-key-2', proto => 'AES' });

# with the entries as they are when the backend starts
sub warned {
  config->{device_auth} = [@_];
  config->{device_auth} = [fixup_device_auth()];
  return device_auth_warnings();
}

my @messages = warned({ tag => 'v3', user => 'u', %priv });
is scalar @messages, 1, 'device_auth_warnings__priv_without_auth__warns';
like $messages[0] || '', qr/tag "v3" has priv but no auth/,
  'device_auth_warnings__priv_without_auth__names_the_entry';
unlike $messages[0] || '', qr/not-a-real-key/,
  'device_auth_warnings__priv_without_auth__leaves_the_password_out';

my %session = App::Netdisco::Transport::SNMP::_mk_info_commargs({ user => 'u', %priv });
is $session{SecLevel}, 'noAuthNoPriv', 'mkInfoCommargs__priv_without_auth__is_what_the_warning_says';

is scalar(warned({ tag => 'v3', user => 'u', %priv, only => 'vendor:cisco' })), 2,
  'device_auth_warnings__entry_with_two_faults__warns_of_both';

my @quiet = (
  ['auth_and_priv', { tag => 'v3', user => 'u', %auth, %priv }],
  ['auth_only',     { tag => 'v3', user => 'u', %auth }],
  ['user_only',     { tag => 'v3', user => 'u' }],
  ['community',     { tag => 'v2', community => 'c', %priv }],
  ['ssh',           { tag => 'cli', driver => 'cli', platform => 'IOS', username => 'u', password => 'p' }],
);
foreach my $case (@quiet) {
  my ($name, $stanza) = @$case;
  is_deeply [warned($stanza)], [], "device_auth_warnings__${name}__is_silent";
}

done_testing;
