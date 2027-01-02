#!/usr/bin/env perl

# A node seen on the same switch port in another VLAN kept its row for the
# old VLAN active: store_node archived the MAC's rows only on other ports in
# the same VLAN. So after a port moved from VLAN 10 to VLAN 20 the Ports tab
# listed the host twice, once "(on vlan 10)", and VLAN 10's node lists and the
# API counted it until expire_nodes, 90 days by default.
#
# Claims, kept apart:
#   - a MAC seen on a port in a new VLAN has its row in the old VLAN on that
#     port archived, and time_recent moves as for a port move;
#   - a MAC seen in a known VLAN has its VLAN 0 rows on any port of that switch
#     archived, after a short read too: the first read that gives a switch's
#     VLANs, as on EXOS from SNMP::Info 3.986002, left the host there twice;
#   - a MAC seen in two VLANs of one port in the same read (a trunk to a
#     hypervisor or router) stays active in both, also when a filter drops it
#     from one of them (macsuck_no_vlan, an uplink, a neighbour's MAC on a
#     topology edge port) or sanity_macs moves it to a LAG master;
#   - a MAC seen only in VLAN 0 archives nothing on its port, but its rows on
#     other ports and switches as before, after a short read too;
#   - other MACs, other ports (apart from VLAN 0 rows) and other switches are
#     left alone;
#   - after a short forwarding table walk no known VLAN's row on the port is
#     archived, nor after a CLI read that failed, was refused or never got back
#     to the prompt, even when the SNMP read before it was whole, nor when a
#     site's own worker said its read was short; the rows read are stored;
#   - a VLAN the SNMP session could not be switched to is not read, so it gets
#     no MACs from the VLAN before, and nothing on the port is archived;
#   - with enable_incomplete_walk_protection off, no SNMP read counts as whole;
#   - node_freshness archives the nodes a whole read did not see, and none after
#     a read that was cut short, which the job log says, or that failed, where
#     the log has only the failure;
#   - a pseudo device with no SNMP keeps its rows in other VLANs of the port.
#
# The store worker runs for real, with sanity_macs, against a node table in
# an in-memory SQLite database, so the conditions store_node builds are run
# by a real SQL engine without a Netdisco database. When a Netdisco database
# is reachable the same cases also run against it, rolled back. The SNMP
# worker runs against a fake SNMP::Info for the short walk case.
#
# No DANCER_ENVDIR=/dev/null here: that empties the DSN, and the PostgreSQL
# pass needs a real one.

use strict;
use warnings;
no warnings 'once';

use Test::More 0.88;

{
    package NetdiscoSchema;
    use App::Netdisco;
    use Dancer qw/:moose :script/;
    use Dancer::Plugin::DBIC 'schema';
    sub connected { my $s = schema('netdisco'); $s->storage->dbh_do(sub { $_[1]->do('SELECT 1') }); return $s }
}

use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Transport::SSH ();
use App::Netdisco::SSHCollector::Platform::IOSXE ();
use App::Netdisco::Worker::Plugin::Macsuck::Nodes ();
use Dancer qw/:moose :script !pass/;
use lib 'xt/lib';
use Test::Netdisco::FakeSSH;

set logger => 'null';
config->{'enable_incomplete_walk_protection'} = 1;

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

my $NODES = 'App::Netdisco::Worker::Plugin::Macsuck::Nodes';
my ($db, $port_macs);
my $THEN = '2026-11-01 00:00:00';
my $NOW  = '2026-12-30 12:00:00';

# schema('netdisco') as store_node sees it: the node table of $db, and no
# OUI, as the Manufacturer lookup is PostgreSQL only
package FakeSchema;
sub new       { bless {}, $_[0] }
sub resultset { $_[1] eq 'Manufacturer' ? 'FakeManufacturer' : $db->resultset($_[1]) }
sub txn_do    { shift; $db->txn_do(@_) }

package FakeManufacturer;
sub search { $_[0] }
sub first  { undef }

package FakePort;
sub new    { my ($class, %col) = @_; bless {%col}, $class }
sub update { my ($self, $set) = @_; $self->{$_} = $set->{$_} for keys %$set; $self }
for my $col (qw/port is_uplink neighbor remote_ip remote_id remote_type slave_of is_master/) {
  no strict 'refs';
  *{"FakePort::$col"} = sub { $_[0]{$col} };
}

package FakePorts;
sub new { bless {}, $_[0] }
sub all { () }

package FakeSNMP;
sub new { my ($class, %m) = @_; bless { walk_failures => [], %m }, $class }
# a table an earlier worker read short is cached: reading it again records
# nothing new, and only its status tells
sub walk_status {
  my ($self, $m) = @_;
  return unless $self->{short_before} and $m eq $self->{short_before};
  return $self->{outcome} ||= { method => $m, leaf => $m, reason => 'timeout',
    rows => 1, walk => 'bulkwalk', complete => 0 };
}
our $AUTOLOAD;
sub AUTOLOAD {
  my $self = shift;
  (my $m = $AUTOLOAD) =~ s/.*:://;
  return if $m eq 'DESTROY';
  # a walk that comes back short records its outcome, as SNMP::Info does
  push @{ $self->{walk_failures} },
    { method => $m, leaf => $m, reason => 'timeout', rows => 1, walk => 'bulkwalk' }
    if $self->{short} and $m eq $self->{short};
  return $self->{$m};
}

# one table for each VLAN, as Cisco gives them. as in SNMP::Info, a switch
# makes a new session, and one that fails leaves the session and what it read
package FakeCisco;
our @ISA = ('FakeSNMP');
sub session { $_[0]{session} }
sub fw_mac  { $_[0]{tables}{ $_[0]{in_vlan} } || {} }
sub update {
  my ($self, %to) = @_;
  my $vlan = ($to{Community} =~ m/\@(\d+)\z/ ? $1 : 0);
  return if $vlan and $vlan == ($self->{refuses} || 0);
  $self->{in_vlan} = $vlan;
  return $self->{session} = {};
}

package main;

# neither database here is deployed by netdisco-db-deploy
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /currently unversioned/ };

{
  no warnings 'redefine';
  no strict 'refs';
  *{"${NODES}::schema"} = sub { FakeSchema->new };
  *{"${NODES}::get_port_macs"} = sub { $port_macs || {} };
  # SQLite has no interval, so there every row older than the read is stale
  my $archive = \&{"${NODES}::archive_stale_nodes"};
  *{"${NODES}::archive_stale_nodes"} = sub {
    return $archive->(@_) if $db->storage->sqlt_type eq 'PostgreSQL' or not setting('node_freshness');
    return $db->resultset('Node')->search({ switch => $_[0]->ip, -bool => 'active',
      time_last => { '<' => $NOW } })->update({ active => \'false' });
  };
}

my $SW   = '192.0.2.1';
my $SW2  = '192.0.2.2';
my $HOST = '02:00:00:00:52:01';
my $PEER = '02:00:00:00:52:02';
my $NBR  = '02:00:00:00:52:03';

my $device = App::Netdisco::DB->resultset('Device')->new_result({ ip => $SW });
$device->in_storage(1);

sub store_worker {
  return (grep { ref } map { @{ $_ || [] } }
    values %{ vars->{'workers'}{'macsuck'}{'store'}{'nodes'} || {} })[0];
}

sub main_worker {
  my $prio = setting('driver_priority')->{$_[0]};
  return (grep { ref }
    @{ vars->{'workers'}{'macsuck'}{'main'}{'nodes'}{$prio} || [] })[0];
}

sub job { App::Netdisco::Backend::Job->new({ job => 0, device => $device, action => 'macsuck' }) }

sub seed {
  my $node = $db->resultset('Node');
  foreach my $r (@_) {
    my ($switch, $port, $vlan, $mac, $active) = @$r;
    $node->create({ switch => $switch, port => $port, vlan => $vlan, mac => $mac,
      active => ($active ? \'true' : \'false'),
      time_first => $THEN, time_recent => $THEN, time_last => $THEN });
  }
}

sub state_of {
  my ($switch, $port, $vlan, $mac) = @_;
  my $row = $db->resultset('Node')->search({
    switch => $switch, port => $port, vlan => $vlan, mac => $mac })->single;
  return $row ? ($row->active ? 'active' : 'archived') : 'none';
}

sub recent_of {
  my $row = $db->resultset('Node')->search({
    switch => $_[0], port => $_[1], vlan => $_[2], mac => $_[3] })->single;
  return $row ? $row->time_recent : undef;
}

sub last_of {
  my $row = $db->resultset('Node')->search({
    switch => $_[0], port => $_[1], vlan => $_[2], mac => $_[3] })->single;
  return $row ? $row->time_last : undef;
}

# the store phase after the main phase left $fwtable and, when it was short,
# the flag; ports default to plain edge ports. returns the worker's status
sub macsuck_store {
  my (%arg) = @_;
  my $fwtable = $arg{fwtable};
  my %ports = %{ $arg{ports} || {} };
  foreach my $vlan (keys %$fwtable) {
    $ports{$_} ||= FakePort->new(port => $_) for keys %{ $fwtable->{$vlan} };
  }
  $port_macs = $arg{port_macs};
  vars->{'fwtable'} = $fwtable;
  vars->{'device_ports'} = \%ports;
  vars->{'macsuck_vlan_names'} = undef;
  vars->{'timestamp'} = $db->storage->sqlt_type eq 'PostgreSQL'
    ? "'$NOW'::timestamp" : "'$NOW'";
  no warnings 'redefine';
  local *App::Netdisco::Backend::Job::best_status = sub { $arg{status} || 'info' };
  no strict 'refs';
  local *{'App::Netdisco::DB::Result::Device::update'} = sub { $_[0] };
  store_worker()->(job());
}

# an IOS-XE switch with these rows in "show mac address-table"; the layout is
# made up from the one IOS.pm quotes, not a capture
sub iosxe_ssh {
  return Test::Netdisco::FakeSSH->new(text => join "\n",
    '#prompt: sw1#',
    '#--- terminal length 0',
    '#--- show mac address-table',
    '          Mac Address Table',
    '-------------------------------------------',
    '',
    'Vlan    Mac Address       Type        Ports',
    '----    -----------       --------    -----',
    @_,
    '#--- exit', '');
}

# the CLI worker with the real collector, or with no session when $ssh is undef;
# returns the table it leaves for the store phase
sub cli_gather {
  my ($ssh, $platform, $auth) = @_;
  my $expect = $ssh ? $ssh->install_expect : undef;
  my $session = $ssh ? MySession->new(ssh => $ssh, auth => {}, host => $SW,
    platform => ($platform || App::Netdisco::SSHCollector::Platform::IOSXE->new)) : undef;
  local config->{'device_auth'} = [$auth || { tag => 'test', driver => 'cli', platform => 'IOSXE' }];
  no warnings 'redefine';
  local *App::Netdisco::Transport::SSH::session_for = sub { $session };
  eval { main_worker('cli')->(job()) };
  return vars->{'fwtable'};
}

# the SNMP worker, which runs before the CLI one: $HOST in VLAN 10 of $port,
# and every walk whole but $short; it cannot connect when $port is undef
sub snmp_gather {
  my ($port, $short) = @_;
  my $snmp = $port && FakeSNMP->new(short => $short, interfaces => { 1 => $port },
    fw_mac => { 7 => $HOST }, fw_port => { 7 => 1 }, bp_index => { 1 => 1 },
    qb_fw_vlan => { 7 => 10 }, snmp_ver => 2, snmp_comm => q{public}, class => q{FakeSNMP});
  local config->{'device_auth'} = [{ tag => 'test', driver => 'snmp', read => 1 }];
  no warnings 'redefine';
  local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
  main_worker('snmp')->(job());
}

# the SNMP worker on a switch read one VLAN at a time: $tables is each VLAN's
# MACs on Gi1/1, and the switch to VLAN $refuses fails
sub snmp_gather_per_vlan {
  my ($tables, $refuses) = @_;
  # an error from before is still there after a switch that works
  my $snmp = FakeCisco->new(tables => $tables, refuses => $refuses, in_vlan => 0,
    session => {}, error => 'left from before', interfaces => { 1 => 'Gi1/1' },
    fw_port => { 7 => 1 }, bp_index => { 1 => 1 }, cisco_comm_indexing => 1,
    snmp_ver => 2, snmp_comm => q{public}, class => q{FakeCisco});
  local config->{'device_auth'} = [{ tag => 'test', driver => 'snmp', read => 1 }];
  no warnings 'redefine';
  no strict 'refs';
  local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
  local *{"${NODES}::get_vlan_list"} = sub { sort keys %$tables };
  main_worker('snmp')->(job());
}

{ package PlatformWithoutMacsuck; sub new { return bless {}, $_[0] } }
{ package PlatformThatDies; sub new { return bless {}, $_[0] } sub macsuck { die "over the limit\n" } }

# each case runs in a transaction that is rolled back
sub case {
  my ($name, $code) = @_;
  subtest $name => sub {
    vars->{'fwtable'} = {};
    vars->{$_} = 0 for qw/macsuck_incomplete macsuck_keep_vlans/;
    eval { $db->txn_do(sub { $code->(); die "rollback\n" }) };
    like $@, qr/rollback/, 'ran and rolled back';
  };
}

sub cases {

  case 'portMovedVlan__old_vlan_row__archived' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1]);
    macsuck_store(fwtable => { 20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'archived', 'VLAN 10 row archived';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'active', 'VLAN 20 row active';
    like recent_of($SW, 'Gi1/1', '20', $HOST), qr/^\Q$NOW\E/, 'time_recent is the move';
  };

  case 'portMovedVlan__moved_back__old_row_active_again' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 0], [$SW, 'Gi1/1', '20', $HOST, 1]);
    macsuck_store(fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active', 'VLAN 10 row active again';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'archived', 'VLAN 20 row archived';
    like recent_of($SW, 'Gi1/1', '10', $HOST), qr/^\Q$NOW\E/, 'time_recent is the return';
  };

  case 'sameVlanSeenAgain__time_recent__unchanged' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1]);
    macsuck_store(fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active';
    like recent_of($SW, 'Gi1/1', '10', $HOST), qr/^\Q$THEN\E/, 'nothing moved';
  };

  case 'twoVlansOnePort_sameRead__both_active' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1], [$SW, 'Gi1/1', '20', $HOST, 1]);
    macsuck_store(fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } },
                               20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active', 'VLAN 10 row active';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'active', 'VLAN 20 row active';
  };

  case 'twoVlansOnePort_newVlanAdded__both_active' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1]);
    macsuck_store(fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } },
                               200 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active', 'VLAN 10 row active';
    is state_of($SW, 'Gi1/1', '200', $HOST), 'active', 'VLAN 200 row active';
  };

  case 'threeVlansOnePort_oneLeft__only_that_archived' => sub {
    seed(map { [$SW, 'Gi1/1', $_, $HOST, 1] } qw/10 20 30/);
    macsuck_store(fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } },
                               30 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'archived', 'only the VLAN it left';
    is state_of($SW, 'Gi1/1', '30', $HOST), 'active';
  };

  case 'vlanZeroRow_knownVlanSeen__archived' => sub {
    seed([$SW, 'Gi1/1', '0', $HOST, 1]);
    macsuck_store(fwtable => { 0  => { 'Gi1/1' => { $HOST => 1 } },
                               20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '0', $HOST), 'archived', 'unknown VLAN row archived';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'active';
  };

  foreach my $short (0, 1) {
    my $read = $short ? 'shortRead' : 'wholeRead';
    case "vlanZeroRows_knownVlanSeen_${read}__archived_on_every_port" => sub {
      seed([$SW, 'Gi1/1', '0', $HOST, 1], [$SW, 'Gi1/2', '0', $HOST, 1],
           [$SW, 'Gi1/1', '0', $PEER, 1], [$SW2, 'Gi1/1', '0', $HOST, 1]);
      vars->{'macsuck_incomplete'} = $short;
      macsuck_store(fwtable => { 20 => { 'Gi1/2' => { $HOST => 1 } } });
      is state_of($SW, 'Gi1/1', '0', $HOST), 'archived', 'the port it left';
      is state_of($SW, 'Gi1/2', '0', $HOST), 'archived', 'the port it is on';
      is state_of($SW, 'Gi1/2', '20', $HOST), 'active', 'VLAN 20 row active';
      is state_of($SW, 'Gi1/1', '0', $PEER), 'active', 'another MAC';
      is state_of($SW2, 'Gi1/1', '0', $HOST), 'active', 'another switch (as before)';
    };
  }

  # one MAC on two ports, one of them without a VLAN: the store phase does not
  # write or refresh that VLAN 0 entry, so its row is from an earlier read
  case 'vlanZeroAndKnownVlanSeen__different_ports__only_known_vlan_active' => sub {
    seed([$SW, 'Gi1/1', '0', $HOST, 1]);
    macsuck_store(fwtable => { 0  => { 'Gi1/1' => { $HOST => 1 } },
                               20 => { 'Gi1/2' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '0', $HOST), 'archived', 'VLAN 0 row';
    is state_of($SW, 'Gi1/2', '20', $HOST), 'active', 'VLAN 20 row';
  };

  # with the walk protection off every SNMP read counts as short, so a short
  # read must not keep the old row of a host that moved to a port without VLANs
  case 'shortRead_onlyVlanZeroSeen__old_ports__archived_as_before' => sub {
    seed([$SW, 'Gi1/1', '0', $HOST, 1], [$SW, 'Gi1/3', '20', $HOST, 1],
         [$SW2, 'Gi1/1', '20', $HOST, 1]);
    vars->{'macsuck_incomplete'} = 1;
    macsuck_store(fwtable => { 0 => { 'Gi1/2' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '0', $HOST), 'archived', 'VLAN 0 row';
    is state_of($SW, 'Gi1/3', '20', $HOST), 'archived', 'known VLAN row';
    is state_of($SW2, 'Gi1/1', '20', $HOST), 'archived', 'known VLAN row on another switch';
  };

  case 'onlyVlanZeroSeen__known_vlan_row__kept' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1], [$SW, 'Gi1/1', '0', $PEER, 1]);
    macsuck_store(fwtable => { 0 => { 'Gi1/1' => { $HOST => 1, $PEER => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active', 'VLAN 10 row kept';
    is state_of($SW, 'Gi1/1', '0', $HOST), 'active', 'VLAN 0 row stored';
    like recent_of($SW, 'Gi1/1', '0', $PEER), qr/^\Q$THEN\E/,
      'VLAN 0 row seen again: nothing moved';
  };

  case 'portMovedVlan__others__untouched' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1],
         [$SW, 'Gi1/1', '10', $PEER, 1],
         [$SW, 'Gi1/2', '10', $HOST, 1],
         [$SW2, 'Gi1/1', '10', $HOST, 1]);
    macsuck_store(fwtable => { 20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'archived', 'this port, old VLAN';
    is state_of($SW, 'Gi1/1', '10', $PEER), 'active', 'another MAC on the port';
    is state_of($SW, 'Gi1/2', '10', $HOST), 'active', 'another port, other VLAN (as before)';
    is state_of($SW2, 'Gi1/1', '10', $HOST), 'active', 'another switch, same port name';
  };

  case 'portMoved_sameVlan__old_port__archived_as_before' => sub {
    seed([$SW, 'Gi1/2', '20', $HOST, 1], [$SW2, 'Gi1/1', '20', $HOST, 1]);
    macsuck_store(fwtable => { 20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/2', '20', $HOST), 'archived';
    is state_of($SW2, 'Gi1/1', '20', $HOST), 'archived';
  };

  case 'lagMembers_twoVlans__both_active_on_master' => sub {
    seed([$SW, 'Po1', '10', $HOST, 1], [$SW, 'Po1', '20', $HOST, 1]);
    macsuck_store(
      fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } },
                   20 => { 'Gi1/2' => { $HOST => 1 } } },
      ports => {
        'Gi1/1' => FakePort->new(port => 'Gi1/1', slave_of => 'Po1'),
        'Gi1/2' => FakePort->new(port => 'Gi1/2', slave_of => 'Po1'),
        'Po1'   => FakePort->new(port => 'Po1', is_master => 1, is_uplink => 1),
      });
    is state_of($SW, 'Po1', '10', $HOST), 'active';
    is state_of($SW, 'Po1', '20', $HOST), 'active';
  };

  case 'lagMember_newVlan__old_row_on_master__archived' => sub {
    seed([$SW, 'Po1', '10', $HOST, 1]);
    macsuck_store(
      fwtable => { 20 => { 'Gi1/1' => { $HOST => 1 } } },
      ports => {
        'Gi1/1' => FakePort->new(port => 'Gi1/1', slave_of => 'Po1'),
        'Po1'   => FakePort->new(port => 'Po1', is_master => 1, is_uplink => 1),
      });
    is state_of($SW, 'Po1', '10', $HOST), 'archived';
    is state_of($SW, 'Po1', '20', $HOST), 'active';
  };

  # sanity_macs drops what one member shows, here as it is an uplink, or moves
  # it to the master, but the LAG saw the MAC in both VLANs. with a neighbour's
  # MAC in the table it does either to one member, by hash order
  case 'lagMembers_oneDropped__both_active_on_master' => sub {
    seed([$SW, 'Po1', '10', $HOST, 1], [$SW, 'Po1', '20', $HOST, 1]);
    macsuck_store(
      fwtable => { 10 => { 'Gi1/1' => { $HOST => 1 } },
                   20 => { 'Gi1/2' => { $HOST => 1 } } },
      ports => {
        'Gi1/1' => FakePort->new(port => 'Gi1/1', slave_of => 'Po1'),
        'Gi1/2' => FakePort->new(port => 'Gi1/2', slave_of => 'Po1', is_uplink => 1),
        'Po1'   => FakePort->new(port => 'Po1', is_master => 1, is_uplink => 1),
      });
    like last_of($SW, 'Po1', '10', $HOST), qr/^\Q$NOW\E/, 'VLAN 10 row refreshed';
    like last_of($SW, 'Po1', '20', $HOST), qr/^\Q$THEN\E/, 'VLAN 20 row not refreshed (as before)';
    is state_of($SW, 'Po1', '20', $HOST), 'active', 'nor archived';
  };

  # a switch that gives all its VLANs in one table shows a skipped one too
  case 'skippedVlan_stillRead__row__kept' => sub {
    local config->{'macsuck_no_vlan'} = [200];
    seed([$SW, 'Gi1/9', '200', $PEER, 1], [$SW, 'Po1', '200', $HOST, 1]);
    macsuck_store(
      fwtable => { 10  => { 'Gi1/1' => { $HOST => 1 }, 'Gi1/9' => { $PEER => 1 } },
                   200 => { 'Gi1/1' => { $HOST => 1 }, 'Gi1/9' => { $PEER => 1 } } },
      ports => {
        'Gi1/1' => FakePort->new(port => 'Gi1/1', slave_of => 'Po1'),
        'Po1'   => FakePort->new(port => 'Po1', is_master => 1, is_uplink => 1),
      });
    like last_of($SW, 'Gi1/9', '200', $PEER), qr/^\Q$THEN\E/, 'VLAN 200 skipped';
    is state_of($SW, 'Gi1/9', '200', $PEER), 'active', 'plain port';
    is state_of($SW, 'Po1', '200', $HOST), 'active', 'LAG master';
  };

  # sanity_macs keeps a neighbour's MAC on a topology edge port in one VLAN
  # only, whichever it met last, but the switch saw it in both
  case 'edgePortNeighbour_twoVlans__both_active' => sub {
    seed([$SW, 'Gi1/48', '10', $NBR, 1], [$SW, 'Gi1/48', '20', $NBR, 1]);
    macsuck_store(
      fwtable => { 10 => { 'Gi1/48' => { $NBR => 1, $HOST => 1 } },
                   20 => { 'Gi1/48' => { $NBR => 1 } } },
      port_macs => { $NBR => '192.0.2.99' });
    is state_of($SW, 'Gi1/48', '10', $NBR), 'active';
    is state_of($SW, 'Gi1/48', '20', $NBR), 'active';
    is state_of($SW, 'Gi1/48', '10', $HOST), 'none', 'hosts behind it not stored (as before)';
  };

  case 'shortWalk__other_vlan_rows__kept' => sub {
    seed([$SW, 'Gi1/1', '10', $HOST, 1]);
    vars->{'macsuck_incomplete'} = 1;
    macsuck_store(fwtable => { 20 => { 'Gi1/1' => { $HOST => 1 } } });
    is state_of($SW, 'Gi1/1', '10', $HOST), 'active', 'VLAN 10 row kept';
    is state_of($SW, 'Gi1/1', '20', $HOST), 'active';
  };

  case 'perVlanSnmp_switchFailed__vlan_not_read__its_rows_kept' => sub {
    seed([$SW, 'Gi1/1', '20', $HOST, 1], [$SW, 'Gi1/1', '30', $HOST, 1]);
    snmp_gather_per_vlan({ 10 => { 7 => $PEER }, 20 => { 7 => $HOST }, 30 => { 7 => $HOST } }, 20);
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, 'Gi1/1', '20', $HOST), 'active', 'VLAN 20 row kept';
    is state_of($SW, 'Gi1/1', '20', $PEER), 'none', 'VLAN 10 MAC not filed under VLAN 20';
    is state_of($SW, 'Gi1/1', '10', $PEER), 'active', 'VLAN 10 MAC stored';
    like last_of($SW, 'Gi1/1', '30', $HOST), qr/^\Q$NOW\E/, 'VLAN 30 row refreshed';
  };

  case 'perVlanSnmp_allRead__old_vlan_row__archived' => sub {
    seed([$SW, 'Gi1/1', '20', $HOST, 1]);
    snmp_gather_per_vlan({ 10 => { 7 => $PEER }, 20 => {}, 30 => { 7 => $HOST } });
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, 'Gi1/1', '20', $HOST), 'archived', 'VLAN 20 row archived';
    is state_of($SW, 'Gi1/1', '10', $PEER), 'active', 'VLAN 10 MAC stored';
    is state_of($SW, 'Gi1/1', '30', $HOST), 'active', 'VLAN 30 MAC stored';
  };

  my $row = '  10    0200.0000.5201    DYNAMIC     Gi1/0/1';
  my $port = 'GigabitEthernet1/0/1';

  case 'iosxeCli_wholeRead__old_vlan_row__archived' => sub {
    seed([$SW, $port, '200', $HOST, 1]);
    macsuck_store(fwtable => cli_gather(iosxe_ssh($row)));
    is state_of($SW, $port, '10', $HOST), 'active', 'the row read is stored';
    is state_of($SW, $port, '200', $HOST), 'archived', 'VLAN 200 row archived';
  };

  # the output stops after VLAN 10 and the prompt never comes, so VLAN 200 is
  # unread, not empty
  case 'iosxeCli_cutOff__row_read_stored_unread_vlan_row__kept' => sub {
    seed([$SW, $port, '10', $HOST, 1], [$SW, $port, '200', $HOST, 1]);
    macsuck_store(fwtable => cli_gather(
      iosxe_ssh($row)->timeout_on('show mac address-table')));
    like last_of($SW, $port, '10', $HOST), qr/^\Q$NOW\E/, 'the row read is refreshed';
    is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
  };

  # an account that may not run the command gets a line of text and the prompt
  my $refused = sub {
    my $ssh = iosxe_ssh();
    $ssh->{table}{'show mac address-table'} = "% Authorization failed.\n";
    return $ssh;
  };

  # an entry with no platform, as for a Python worklet, never gives a session
  my @python = (undef, undef, { tag => 'test', driver => 'cli' });

  # SNMP sees VLAN 10 and only the CLI sees VLAN 200
  foreach my $how (
    [ 'cutOff',    1, sub { iosxe_ssh($row)->timeout_on('show mac address-table') } ],
    [ 'refused',   1, $refused ],
    [ 'noSession', 1, sub { undef } ],
    [ 'forPython', 1, sub { @python } ],
    [ 'died',      1, sub { iosxe_ssh(), PlatformThatDies->new } ],
    [ 'readWhole', 0, sub { iosxe_ssh($row) } ],
    [ 'noMacsuck', 0, sub { iosxe_ssh(), PlatformWithoutMacsuck->new } ],
  ) {
    my ($name, $kept, $cli) = @$how;
    my $state = $kept ? 'active' : 'archived';
    case "snmpWhole_thenCli_${name}__cli_only_row__$state" => sub {
      seed([$SW, $port, '10', $HOST, 1], [$SW, $port, '200', $HOST, 1]);
      snmp_gather($port);
      cli_gather($cli->());
      macsuck_store(fwtable => vars->{'fwtable'});
      is state_of($SW, $port, '10', $HOST), 'active', 'VLAN 10 row';
      is state_of($SW, $port, '200', $HOST), $state, 'VLAN 200 row';
    };
  }

  case 'snmpShort_thenCli_readWhole__other_vlan_row__kept' => sub {
    seed([$SW, $port, '200', $HOST, 1]);
    snmp_gather($port, 'fw_mac');
    cli_gather(iosxe_ssh($row));
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
  };

  case 'snmpNoSession_thenCli_readWhole__other_vlan_row__kept' => sub {
    seed([$SW, $port, '200', $HOST, 1]);
    snmp_gather(undef);
    cli_gather(iosxe_ssh($row));
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, $port, '10', $HOST), 'active', 'the row read is stored';
    is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
  };

  # a site's own worker may fill part of the table before the SNMP one runs
  case 'flagSetBySiteWorker_thenSnmpWhole__other_vlan_row__kept' => sub {
    seed([$SW, $port, '200', $HOST, 1]);
    vars->{'macsuck_incomplete'} = 1;
    snmp_gather($port);
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, $port, '10', $HOST), 'active', 'the row read is stored';
    is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
  };

  # $PEER, seen before, is not in the table read now
  foreach my $how (
    # what was read, what $PEER is then, best status of the main phase
    [ 'wholeWalk',             'archived', 'done',  sub { snmp_gather($port) } ],
    [ 'shortWalk',             'active',   'done',  sub { snmp_gather($port, 'fw_mac') } ],
    [ 'noConnection',          'active',   'defer', sub { snmp_gather(undef) } ],
    [ 'noWorkerRan',           'active',   'info',  sub { } ],
    [ 'cliCutOff',             'active',   'done',  sub {
        cli_gather(iosxe_ssh($row)->timeout_on('show mac address-table')) } ],
    [ 'cliNoSession',          'active',   'done',  sub { snmp_gather($port); cli_gather(undef) } ],
    [ 'cliForPython',          'archived', 'done',  sub { snmp_gather($port); cli_gather(@python) } ],
    [ 'cliWhole_pseudoDevice', 'archived', 'done',  sub {
        local $device->{_column_data}{is_pseudo} = 1;
        snmp_gather(undef); cli_gather(iosxe_ssh($row)) } ],
    [ 'protectionOff',         'archived', 'done',  sub {
        config->{'enable_incomplete_walk_protection'} = 0; snmp_gather($port) } ],
  ) {
    my ($name, $peer, $status, $read) = @$how;
    case "nodeFreshness_${name}__unseen_node__$peer" => sub {
      local config->{'node_freshness'} = 60;
      local config->{'enable_incomplete_walk_protection'} = 1;
      seed([$SW, 'Gi1/0/2', '10', $PEER, 1]);
      $read->();
      my $log = macsuck_store(fwtable => vars->{'fwtable'}, status => $status)->log;
      is state_of($SW, 'Gi1/0/2', '10', $PEER), $peer, 'the node not seen';
      ($peer eq 'active' && $status eq 'done' ? \&like : \&unlike)
        ->($log, qr/kept nodes not seen/, 'the job log');
    };
  }

  case 'pseudoDevice_noSnmp_cliWhole__other_vlan_row__kept' => sub {
    local $device->{_column_data}{is_pseudo} = 1;
    seed([$SW, $port, '200', $HOST, 1]);
    snmp_gather(undef);
    cli_gather(iosxe_ssh($row));
    macsuck_store(fwtable => vars->{'fwtable'});
    is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
  };

  foreach my $short ('fw_mac', undef) {
    my $walk = $short ? 'shortWalk' : 'wholeWalk';
    case "protectionOff_${walk}__other_vlan_row__kept" => sub {
      local config->{'enable_incomplete_walk_protection'} = 0;
      seed([$SW, $port, '200', $HOST, 1]);
      snmp_gather($port, $short);
      macsuck_store(fwtable => vars->{'fwtable'});
      is state_of($SW, $port, '10', $HOST), 'active', 'the row read is stored';
      is state_of($SW, $port, '200', $HOST), 'active', 'VLAN 200 row kept';
    };
  }
}

# only a table that stops before the prompt says so, and its last line may be
# half a port name
subtest 'iosxeMacsuck__empty_or_cut_off_table__told_apart' => sub {
  my $iosxe = App::Netdisco::SSHCollector::Platform::IOSXE->new;
  my $expect = iosxe_ssh()->install_expect;
  is_deeply [ $iosxe->macsuck($SW, iosxe_ssh(), {}) ], [ {} ], 'an empty table is not cut off';

  my $cut = iosxe_ssh('  10    0200.0000.5201    DYNAMIC     Gi1/0/1',
    '  10    0200.0000.5202    DYNAMIC     Gi1/0/12')->timeout_on('show mac address-table');
  $cut->{table}{'show mac address-table'} =~ s/2\n\z//;
  my $rows = { 10 => { 'GigabitEthernet1/0/1' => { $HOST => 1 } } };
  is_deeply [ $iosxe->macsuck($SW, $cut, {}) ], [ $rows, 1 ], 'cut off: the whole rows, and it says so';
  is_deeply scalar($iosxe->macsuck($SW, $cut, {})), $rows, 'cut off, in scalar context: the rows';

  # Expect has no text to give when select() itself fails
  no warnings 'redefine';
  my $real = \&Test::Netdisco::FakeSSH::Expect::expect;
  local *Test::Netdisco::FakeSSH::Expect::expect = sub {
    my ($last) = reverse $_[0]{ssh}->commands;
    return $real->(@_) unless $last and $last eq 'show mac address-table';
    return (undef, '4:Bad file descriptor');
  };
  is_deeply [ $iosxe->macsuck($SW, iosxe_ssh(), {}) ], [ {}, 1 ], 'no text at all: cut off';
};

# the SNMP worker flags a short forwarding table walk for the store phase
subtest 'snmpWorker__short_walk__flagged' => sub {
  my $gather = main_worker('snmp');
  ok $gather, 'the SNMP worker is registered' or return;
  local config->{'device_auth'} = [{ tag => 'test', driver => 'snmp', read => 1 }];

  foreach my $short ('', qw/fw_mac fw_port bp_index qb_fw_vlan/) {
    my $snmp = FakeSNMP->new(
      short => $short, interfaces => { 1 => 'Gi1/1' },
      fw_mac => { 7 => $HOST }, fw_port => { 7 => 1 }, bp_index => { 1 => 1 },
      qb_fw_vlan => { 7 => 20 }, snmp_ver => 2, snmp_comm => q{public}, class => q{FakeSNMP});
    no warnings 'redefine';
    local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
    vars->{'fwtable'} = {};
    vars->{'macsuck_incomplete'} = 0;
    $gather->(job());
    is_deeply vars->{'fwtable'}, { 20 => { 'Gi1/1' => { $HOST => 1 } } },
      ($short ? "short $short walk: rows read still kept" : 'whole walk: rows read');
    is vars->{'macsuck_incomplete'}, ($short ? 1 : 0),
      ($short ? "short $short walk: flagged" : 'whole walk: not flagged');
  }
};

subtest 'snmpWorker__table_already_read_short__flagged' => sub {
  local config->{'device_auth'} = [{ tag => 'test', driver => 'snmp', read => 1 }];

  foreach my $short (qw/interfaces fw_mac fw_port bp_index qb_fw_vlan/) {
    my $snmp = FakeSNMP->new(
      short_before => $short, interfaces => { 1 => 'Gi1/1' },
      fw_mac => { 7 => $HOST }, fw_port => { 7 => 1 }, bp_index => { 1 => 1 },
      qb_fw_vlan => { 7 => 20 }, snmp_ver => 2, snmp_comm => q{public}, class => q{FakeSNMP});
    no warnings 'redefine';
    local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
    vars->{'fwtable'} = {};
    vars->{'macsuck_incomplete'} = 0;
    main_worker('snmp')->(job());
    is vars->{'macsuck_incomplete'}, 1, "$short read short by an earlier worker: flagged";
  }

  # interfaces is built from ifDescr, so a real class has no walk_status for it
  my $snmp = FakeSNMP->new(
    walk_failures => [{ method => 'i_description', leaf => 'ifDescr', reason => 'timeout', rows => 1 }],
    interfaces => { 1 => 'Gi1/1' }, fw_mac => { 7 => $HOST }, fw_port => { 7 => 1 },
    bp_index => { 1 => 1 }, qb_fw_vlan => { 7 => 20 }, snmp_ver => 2,
    snmp_comm => q{public}, class => q{FakeSNMP});
  no warnings 'redefine';
  local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
  vars->{'fwtable'} = {};
  vars->{'macsuck_incomplete'} = 0;
  main_worker('snmp')->(job());
  is vars->{'macsuck_incomplete'}, 1, 'ifDescr read short by an earlier worker: flagged';
};

# netdisco-do runs all its jobs in one process, and a CLI or offline macsuck
# never clears the flag, so one after a short read must not inherit it
subtest 'earlyWorker__flag_left_by_the_last_job__cleared' => sub {
  my ($early) = grep { ref } map { @{ $_ || [] } }
    values %{ vars->{'workers'}{'macsuck'}{'early'}{'nodes'} || {} };
  ok $early, 'the early worker is registered' or return;
  no warnings 'redefine';
  local *App::Netdisco::DB::Result::Device::ports = sub { FakePorts->new };
  vars->{'macsuck_incomplete'} = 1;
  $early->(job());
  is vars->{'macsuck_incomplete'}, 0, 'cleared';
};

# the store phase runs even when the SNMP worker died, so the read counts as
# short until every VLAN has been walked
subtest 'snmpWorker__dies_between_vlans__flagged' => sub {
  local config->{'device_auth'} = [{ tag => 'test', driver => 'snmp', read => 1 }];

  foreach my $dies_in (0, 20) {
    my $snmp = FakeSNMP->new(
      interfaces => { 1 => 'Gi1/1' }, fw_mac => { 7 => $HOST }, fw_port => { 7 => 1 },
      bp_index => { 1 => 1 }, qb_fw_vlan => {});
    no warnings 'redefine';
    no strict 'refs';
    local *App::Netdisco::Transport::SNMP::reader_for = sub { $snmp };
    local *{"${NODES}::get_vlan_list"} = sub { (10, 20) };
    local *{"${NODES}::snmp_comm_reindex"}
      = sub { die "no answer\n" if $_[2] and $_[2] == $dies_in; $_[0]{session} = {} };
    vars->{'fwtable'} = {};
    vars->{'macsuck_incomplete'} = 0;
    eval { main_worker('snmp')->(job()) };
    is $@, ($dies_in ? "no answer\n" : ''), ($dies_in ? 'died in VLAN 20' : 'walked both VLANs');
    ok exists vars->{'fwtable'}->{10}, 'VLAN 10 rows read';
    is vars->{'macsuck_incomplete'}, ($dies_in ? 1 : 0), ($dies_in ? 'flagged' : 'not flagged');
  }
};

# SQLite: a node table with the columns store_node writes
{
  $db = App::Netdisco::DB->connect('dbi:SQLite::memory:', '', '',
    { RaiseError => 1, PrintError => 0 });
  {
    $db->storage->dbh_do(sub { $_[1]->do(q{
      CREATE TABLE node (mac text NOT NULL, switch text NOT NULL,
        port text NOT NULL, vlan text NOT NULL DEFAULT '0', active boolean,
        oui text, time_first timestamp, time_recent timestamp,
        time_last timestamp, PRIMARY KEY (mac, switch, port, vlan))
    }) });
  }
  note 'SQLite ', $db->storage->dbh->{sqlite_version};
  cases();
}

# PostgreSQL, when a Netdisco database is reachable
{
  my $pg = eval { NetdiscoSchema::connected() };
  my $why = $@ || '';
  $why =~ s/\n.*//s;
  SKIP: {
    skip "no usable netdisco database, PostgreSQL pass not run: $why", 1 if not $pg;
    $db = $pg;
    note 'PostgreSQL ', $db->storage->dbh->{pg_server_version};
    subtest 'postgresql' => sub { cases() };
  }
}

done_testing;
