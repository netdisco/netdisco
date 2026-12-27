#!/usr/bin/env perl

# device_identity and reverse_sysname do not renumber a device to an address of
# another device, or to one where another serial number or engine ID answers.

use strict;
use warnings;
no warnings qw/once redefine/;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Plugin::Discover::CanonicalIP ();
use Dancer qw/:script !pass/;

no warnings 'redefine'; # Dancer turns every warning back on
config->{logger} = 'null';

{ package FakeDevice; sub new { return bless { ip => $_[1] }, $_[0] } sub ip { return $_[0]{ip} }
  package FakeDevices;
  sub resultset { return $_[0] }
  sub search { $_[0]{asked} = $_[1]; return $_[0] }
  sub all { return @{ $_[0]{found} } }
  package FakeSNMP; sub new { my $class = shift; return bless {@_}, $class }
  # SNMP::Info gives an empty list for what a device does not have
  sub serial { return $_[0]{serial} // () } sub snmpEngineID { return $_[0]{engine} // () }
}

my ($devices, %lists, $found, $tested);
*App::Netdisco::Worker::Plugin::Discover::CanonicalIP::schema = sub { return $devices };
*App::Netdisco::Worker::Plugin::Discover::CanonicalIP::has_address
  = sub { my ($device, $ip) = @_; return $lists{ $device->ip }{$ip} };
*App::Netdisco::Transport::SNMP::test_connection = sub { $tested = $_[1]; return $found };

my $here = FakeSNMP->new(serial => 'S1', engine => "\x80\x01");
sub refusal {
  my ($others, @rest) = @_;
  $devices = bless { found => [map { FakeDevice->new($_) } @$others] }, 'FakeDevices';
  $tested = undef;
  return App::Netdisco::Worker::Plugin::Discover::CanonicalIP::_refusal(
    FakeDevice->new('192.0.2.1'), $here, '192.0.2.50', @rest);
}

$found = FakeSNMP->new(serial => 'S1', engine => "\x80\x01");
is refusal([]), undef, 'refusal__same_device_answers__is_undef';
is $tested, '192.0.2.50', 'refusal__free_address__tests_that_address';

is refusal(['192.0.2.9']), 'it is an address of 192.0.2.9', 'refusal__other_device_lists_it__names_that_one';
is $tested, undef, 'refusal__other_device_lists_it__does_not_connect';
is $devices->{asked}{'device_ips.vrf'}, '', 'refusal__search__leaves_out_addresses_in_a_vrf';
is_deeply $devices->{asked}{'me.ip'}, { -not_in => ['192.0.2.1', '192.0.2.50'] },
  'refusal__search__leaves_out_this_device_and_the_one_at_the_address';

$lists{'192.0.2.9'}{'192.0.2.1'} = 1;
is refusal(['192.0.2.9']), undef, 'refusal__other_record_of_the_same_device__is_undef';
%lists = ();

$found = FakeSNMP->new(serial => 'S2', engine => "\x80\x01");
is refusal([]), 'the device there has another serial', 'refusal__other_serial__says_so';
$found = FakeSNMP->new(serial => 'S1', engine => "\x80\x02");
is refusal([]), 'the device there has another snmpEngineID', 'refusal__other_engine_id__says_so';
$found = FakeSNMP->new(engine => "\x80\x01");
is refusal([]), 'the device there has another serial', 'refusal__no_serial_there__is_a_difference';

$here = FakeSNMP->new;
$found = FakeSNMP->new(engine => "\x80\x01");
is refusal([]), 'the device there has another snmpEngineID', 'refusal__identity_withheld_here__is_a_difference';
$found = FakeSNMP->new;
is refusal([]), undef, 'refusal__nothing_to_compare__is_undef';

$found = undef;
is refusal([]), 'SNMP connect failed', 'refusal__nothing_answers__says_so';
is refusal([], 1), undef, 'refusal__snapshot_only__does_not_need_an_answer';
is refusal(['192.0.2.9'], 1), 'it is an address of 192.0.2.9',
  'refusal__snapshot_only__still_leaves_the_address_of_another_device';

# The worker runs for real with reverse_sysname naming 192.0.2.50, where a
# record with the same vendor and serial is stored.
{ package FakeStored;
  sub new { my $class = shift; return bless {@_}, $class }
  sub resultset { return $_[0] } sub txn_do { return $_[1]->() }
  # the search in _refusal names device_ips.alias and finds nothing here
  sub search { return bless { %{ $_[0] }, rows => ($_[1]{'device_ips.alias'} ? [] : $_[0]{rows}) }, 'FakeStored' }
  sub all { return @{ $_[0]{rows} } } sub count { return scalar @{ $_[0]{rows} } }
  sub delete { ${ $_[0]{deleted} }++ } sub update { return 1 }
  package FakeKnown; our @ISA = 'FakeDevice';
  sub in_storage { return 1 } sub get_columns { return (ip => $_[0]{ip}) }
  sub vendor { return 'cisco' } sub serial { return 'S1' } sub dns { return undef }
  sub renumber { $_[0]{renumbered} = $_[1]; return 1 }
  package FakeJob; sub new { return bless { device => $_[1] }, $_[0] }
  sub device { return $_[0]{device} } sub id { return undef }
  sub is_cancelled { return 0 } sub is_offline { return 0 } sub only_namespace { return undef }
  package FakeReader; sub name { return 'sw1' } sub offline { return 1 }
}
config->{reverse_sysname} = 1;
config->{device_identity} = [];
config->{discover_no} = config->{discover_only} = [];
config->{device_auth} = [{ driver => 'snmp' }];
*App::Netdisco::Worker::Plugin::Discover::CanonicalIP::ipv4_from_hostname = sub { return '192.0.2.50' };
*App::Netdisco::Transport::SNMP::reader_for = sub { return bless {}, 'FakeReader' };

my ($worker) = map { @$_ } values %{ vars->{'workers'}{'discover'}{'main'}{'canonicalip'} };
sub renumbered {
  my $deleted = 0;
  my $known = FakeKnown->new('192.0.2.1');
  $devices = FakeStored->new(rows => [FakeDevice->new('192.0.2.50')], deleted => \$deleted);
  my $status = $worker->(FakeJob->new($known));
  return ($deleted, $known->{renumbered}, $status->log);
}

%lists = ('192.0.2.50' => { '192.0.2.1' => 1 });
my ($deleted, $target, $log) = renumbered();
is $deleted, 1, 'worker__stored_record_has_the_old_address__deletes_it';
is $target, '192.0.2.50', 'worker__stored_record_has_the_old_address__renumbers';

%lists = ();
($deleted, $target, $log) = renumbered();
is $deleted, 0, 'worker__stored_record_lacks_the_old_address__keeps_it';
is $target, undef, 'worker__stored_record_lacks_the_old_address__does_not_renumber';
like $log, qr/cannot renumber to 192\.0\.2\.50 - in use by a device without the address 192\.0\.2\.1/,
  'worker__stored_record_lacks_the_old_address__says_so';

my $renumber = do { open my $fh, '<', 'lib/App/Netdisco/DB/Result/Device.pm' or die $!; local $/; <$fh> };
like $renumber, qr/ARRAY_REPLACE.*?UPDATE config_version SET version = version \+ 1 WHERE scope = 'acl'.*?if \$acls > 0;/s,
  'renumber__source__has_running_processes_reload_changed_access_lists';

done_testing;
