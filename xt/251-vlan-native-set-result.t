#!/usr/bin/env perl

# Changing a port's native VLAN sets it twice, pvid first, then vlan, and the
# vlan result is the job's result. That is on purpose (2f6c2c0, #172, #1218):
# SNMP::Info cannot tell an access port from a trunk, so the worker tries both.
# On Cisco set_i_pvid writes the trunk native VLAN and succeeds on access ports
# too; most other classes (HP, Arista, Foundry and anything else using
# Bridge.pm's default) refuse set_i_pvid with "VLAN set not supported" and make
# the whole change in set_i_vlan. So a failed pvid set must not fail the job.
#
# What was wrong is what the operator was told. The pvid outcome was thrown
# away, not even logged at debug, so a failed vlan set after a pvid set that
# worked read as if the switch was untouched, when its pvid (on Cisco, the
# trunk native VLAN) had changed. And the failure message printed a literal
# "$device" instead of the device.
#
# The real runner and workers run here. Only the SNMP connection, the port
# lookup, the port ACL, the managed config read and the port row update are
# replaced.

use strict; use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; delete $ENV{ND2_DO_FORCE} }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::ManagedConfig ();
use App::Netdisco::Util::Port ();

use Dancer qw/:moose :script !pass/;

config->{logger} = 'null';
config->{enable_python_worklets} = 0;
config->{device_auth} = [ { driver => 'snmp' } ];

{
  package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

# set_i_<slot> succeeds unless told to fail; i_<slot> reads back what was set
# unless told the device ignored it
my (%fail, %ignore, @sets, @stored);
{
  package FakeSNMP;
  sub new { return bless {}, $_[0] }
  sub error { my $e = $_[0]->{error}; delete $_[0]->{error}; return $e }
  sub clear_cache { return }
  sub _set {
    my ($self, $slot, $value, $iid) = @_;
    push @sets, $slot;
    if ($fail{$slot}) { $self->{error} = $fail{$slot}; return }
    $self->{$slot}->{$iid} = $value unless $ignore{$slot};
    return 1;
  }
  sub set_i_pvid { my $s = shift; $s->_set('pvid', @_) }
  sub set_i_vlan { my $s = shift; $s->_set('vlan', @_) }
  sub i_pvid { return { $_[1] => ($_[0]->{pvid}->{$_[1]} // 1) } }
  sub i_vlan { return { $_[1] => ($_[0]->{vlan}->{$_[1]} // 1) } }
}

{
  package FakePort;
  sub new    { return bless {}, $_[0] }
  sub port   { 'Gi1/0/1' }
  sub update { push @stored, $_[1]; return $_[0] }
}

my $snmp;

# Vlan and Vlan::Core import these when they compile, so they must be replaced
# before the runner loads them. None can reach a database or a device here.
BEGIN {
  no warnings 'redefine';
  *App::Netdisco::Util::Port::get_port       = sub { FakePort->new };
  *App::Netdisco::Util::Port::port_acl_pvid  = sub { 1 };
  *App::Netdisco::Util::Port::get_iid        = sub { 10101 };
  *App::Netdisco::Transport::SNMP::writer_for = sub { $snmp };
  *App::Netdisco::Util::ManagedConfig::_refresh = sub { return };
}

sub run_job {
  my %args = @_;
  %fail = %{ $args{fail} || {} };
  %ignore = %{ $args{ignore} || {} };
  @sets = @stored = ();
  $snmp = FakeSNMP->new;

  my $device = App::Netdisco::DB->resultset('Device')
    ->new_result({ ip => '192.0.2.1' });
  $device->in_storage(1);

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, action => 'vlan', device => $device, port => 'Gi1/0/1',
    subaction => '20', username => 'someone',
  });
  MyWorker->new->run($job);
  return $job;
}

subtest 'vlan__both_sets_work__job_done' => sub {
  my $job = run_job();
  is $job->status, 'done', 'the job succeeds';
  is $job->log, 'Updated [Gi1/0/1] vlan on [192.0.2.1] to [20]', 'the log names the vlan set';
  is_deeply \@sets, [qw/pvid vlan/], 'pvid is set first, then vlan';
  is_deeply \@stored, [{ pvid => 20 }, { vlan => 20 }], 'both are stored';
};

subtest 'vlan__pvid_not_supported_vlan_works__job_done' => sub {
  # most non-Cisco classes: Bridge.pm refuses set_i_pvid, set_i_vlan does it all
  my $job = run_job(fail => { pvid => 'VLAN set not supported.' });
  is $job->status, 'done', 'the job still succeeds, as the vlan set is the change';
  is $job->log, 'Updated [Gi1/0/1] vlan on [192.0.2.1] to [20]', 'the log names the vlan set';
  is_deeply \@sets, [qw/pvid vlan/], 'the vlan set still runs';
  is_deeply \@stored, [{ vlan => 20 }], 'only the vlan is stored';
};

subtest 'vlan__pvid_works_vlan_fails__job_error_says_pvid_changed' => sub {
  # Cisco: vlanTrunkPortNativeVlan takes the pvid on any port, vmVlan is
  # refused on a trunk
  my $job = run_job(fail => { vlan => q{Can't find ifIndex: 10101 - Is it an access port?} });
  is $job->status, 'error', 'the job fails';
  like $job->log, qr/^Failed to set \[Gi1\/0\/1\] vlan to \[20\] on 192\.0\.2\.1: Can't find ifIndex/,
    'the log names the device and the vlan error';
  like $job->log, qr/pvid on 192\.0\.2\.1 was set to \[20\]/,
    'the log says the pvid on the switch did change';
  is_deeply \@stored, [{ pvid => 20 }], 'the pvid is stored, as it is what the switch now has';
};

subtest 'vlan__pvid_works_vlan_not_verified__job_error_says_pvid_changed' => sub {
  my $job = run_job(ignore => { vlan => 1 });
  is $job->status, 'error', 'the job fails';
  like $job->log, qr/^Verify of \[Gi1\/0\/1\] vlan failed on 192\.0\.2\.1/, 'the log says the verify failed';
  like $job->log, qr/pvid on 192\.0\.2\.1 was set to \[20\]/,
    'the log says the pvid on the switch did change';
};

subtest 'vlan__pvid_not_confirmed_vlan_fails__job_error_says_pvid_accepted' => sub {
  # RapidCity before SNMP::Info 3.986002: a tagged port takes the pvid, but
  # there is no i_pvid to read it back with, and set_i_vlan refuses the port
  no warnings 'redefine';
  local *FakeSNMP::i_pvid = sub { return };
  my $job = run_job(fail => { vlan => 'IfIndex: 10101 sends its PVID tagged (tagAll)' });
  is $job->status, 'error', 'the job fails';
  like $job->log, qr/sends its PVID tagged .+pvid on 192\.0\.2\.1 was set to \[20\] first, but that could not be confirmed/,
    'the log gives the vlan error and says the pvid set was accepted';
  is_deeply \@stored, [], 'nothing is stored, as nothing was confirmed';
};

subtest 'vlan__both_fail__job_error_without_pvid_note' => sub {
  my $job = run_job(fail => { pvid => 'VLAN set not supported.', vlan => 'VLAN set not supported.' });
  is $job->status, 'error', 'the job fails';
  is $job->log, 'Failed to set [Gi1/0/1] vlan to [20] on 192.0.2.1: VLAN set not supported.',
    'the log names the device and the vlan error, and claims no pvid change';
  is_deeply \@stored, [], 'nothing is stored';
};

subtest 'vlan__pvid_not_verified_vlan_works__job_done' => sub {
  my $job = run_job(ignore => { pvid => 1 });
  is $job->status, 'done', 'the job succeeds on the vlan set';
  is_deeply \@stored, [{ vlan => 20 }], 'only the vlan is stored';
};

done_testing;
