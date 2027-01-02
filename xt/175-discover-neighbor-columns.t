#!/usr/bin/env perl

use strict; use warnings;
no warnings 'once'; # local *glob = sub {} overrides below are single-use by design

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use lib 'xt/lib';

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Plugin::Discover::Neighbors ();
use DBIx::Class::SQLMaker;

use Try::Tiny;
use Dancer qw/:moose :script !pass/;

# The Neighbors worker runs for real with SNMP stubbed. Each DevicePort
# search-and-update is rendered to SQL by DBIx::Class::SQLMaker and recorded,
# so the WHERE that decides which rows are written is checked without a
# database. Ports no longer lose remote_* and is_uplink to a delete and
# reinsert each discover, so Neighbors clears them itself.

my $CONFIG = config();
$CONFIG->{logger} = 'console';
$CONFIG->{log} = ($ENV{'DANCER_DEBUG'} ? 'debug' : 'error');
Dancer::Logger->init('console', $CONFIG);

{
  package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

config->{'device_auth'} = [{driver => 'snmp'}];
config->{'enable_incomplete_walk_protection'} = 1;
config->{'queue_neighbors'} = 1;
config->{'discover_neighbors'} = 1;

package FakeSNMP;
our $AUTOLOAD;
sub new { my ($class, %vals) = @_; return bless { walk_failures => [], %vals }, $class; }
sub walk_failures { $_[0]{walk_failures} }
sub walk_status { $_[0]{walk_status}{$_[1]} }
sub AUTOLOAD {
  my $self = shift;
  (my $method = $AUTOLOAD) =~ s/.*:://;
  return if $method eq 'DESTROY';
  if (my $failure = delete $self->{fail_on_read}{$method}) {
    push @{ $self->{walk_failures} }, $failure;
    $self->{walk_status}{$method} = $failure;
  }
  # SNMP::Info returns an empty list, not undef, for a method the device does
  # not support, so a caller in list context sees no value at all
  return unless exists $self->{$method};
  return $self->{$method};
}

package FakePortRow;
sub new { my ($class, %cols) = @_; return bless { manual_topo => 0, %cols }, $class; }
sub port { $_[0]{port} }
sub descr { $_[0]{descr} }
sub ip { $_[0]{owner} }
sub device { $_[0]{device} }
sub manual_topo { $_[0]{manual_topo} }
sub slave_of { $_[0]{slave_of} }
sub is_master { $_[0]{is_master} }
sub remote_port { $_[0]{remote_port} }
sub remote_ip { $_[0]{remote_ip} }
sub is_uplink { $_[0]{is_uplink} }
sub discard_changes { $_[0] }
sub store_column { my ($self, $col, $value) = @_; $self->{$col} = $value }
sub update {
  my ($self, $values) = @_;
  push @main::row_updates,
    [ $self->{owner}, $self->{port}, $values, $self, { map {($_ => $self->{$_})} keys %$values } ];
  push @main::update_depths, [ $self->{port}, $main::txn_depth ]
    if ref $values->{manual_topo} and ${ $values->{manual_topo} } eq 'true';
  foreach my $col (keys %$values) {
    my $value = $values->{$col};
    $self->{$col} = ref $value ? (${$value} eq 'true' ? 1 : 0) : $value;
  }
  return $self;
}

package FakePorts;
sub new { my ($class, @rows) = @_; return bless { rows => [@rows] }, $class; }
sub all { @{ $_[0]{rows} } }
sub reset { $_[0] }
sub single { my ($self, $cond) = @_; return (grep { $_->port eq $cond->{port} } $self->all)[0] }
sub get_column { $_[0] }
sub as_query { \['(SELECT port FROM device_port WHERE ip = ?)'] }

package FakeDevicePortRS;
sub search { my ($self, $where) = @_; return bless { where => $where }, ref $self }
sub single {
  my ($self, $cond) = @_;
  return (grep { $_->{owner} eq $cond->{ip} and $_->port eq $cond->{port} } @main::port_rows)[0];
}
# the ports of other devices that have one of these addresses as neighbor
sub all {
  my $where = $_[0]{where};
  my %is_in = map {($_ => 1)} @{ $where->{'me.remote_ip'}{-in} };
  return grep { $_->ip ne $where->{'me.ip'}{'!='} and defined $_->remote_port
    and $is_in{ $_->remote_ip // '' } } @main::port_rows;
}
sub update {
  my ($self, $set) = @_;
  my ($sql, @bind) = DBIx::Class::SQLMaker->new->update('device_port', $set, $self->{where});
  push @main::port_updates, { sql => $sql, bind => [@bind], set => $set, depth => $main::txn_depth };
  return 0;
}

package FakeAliases;
sub get_column { $_[0] }
sub all { @{ $_[0]{aliases} } }

package FakeTopologyRS;
sub search { $_[0] }
sub delete { push @main::topology_delete_depths, $main::txn_depth; 0 }
sub next { shift @{ $_[0]{links} } }

package FakeLink;
sub dev1 { $_[0]{dev1} } sub port1 { $_[0]{port1} }
sub dev2 { $_[0]{dev2} } sub port2 { $_[0]{port2} }

package FakePeer;
sub ip { $_[0]{ip} }
sub name { $_[0]{name} }
sub in_storage { 1 }
sub ports { $_[0]{ports} }

package FakeSchema;
# rolls back the row updates made inside a block that dies, as Netdisco's
# auto_savepoint makes a nested txn_do do, and counts the nesting so a test
# can tell a top-level transaction from a savepoint
sub txn_do {
  my ($self, $code, @args) = @_;
  local $main::txn_depth = $main::txn_depth + 1;
  my $mark = scalar @main::row_updates;
  my @result = eval { $code->(@args) };
  if (my $error = $@) {
    foreach my $undo (reverse splice @main::row_updates, $mark) {
      my ($row, $old) = @{$undo}[3, 4];
      $row->{$_} = $old->{$_} for keys %$old;
    }
    die $error;
  }
  return @result;
}
sub resultset {
  my ($self, $name) = @_;
  return bless({}, 'FakeDevicePortRS') if $name eq 'DevicePort';
  return bless({ links => [ map { bless {%$_}, 'FakeLink' } @main::links ] }, 'FakeTopologyRS')
    if $name eq 'Topology';
  die "unexpected resultset $name";
}

package main;

our (@row_updates, @port_updates, @links, @warnings, @port_rows,
  @update_depths, @topology_delete_depths);
our $txn_depth = 0;

my %device_cols = (
  ip => '192.0.2.1', name => 'switch1', snmp_class => 'SNMP::Info::Layer2',
  custom_fields => '{}', snmp_ver => 2,
);

my %base_snmp = (
  has_topo   => 1,
  interfaces => { 1 => 'Gi1/1', 2 => 'Gi1/2', 3 => 'Gi1/3' },
  c_if       => { '1.1' => 1 },
  c_ip       => { '1.1' => '192.0.2.10' },
  c_port     => { '1.1' => 'Gi0/1' },
  c_id       => { '1.1' => 'peer1' },
  c_platform => { '1.1' => 'switch' },
  c_cap      => {},
);

sub outcome {
  my ($method, %more) = @_;
  return { method => $method, leaf => "MIB::$method", reason => 'timeout',
           rows => 1, walk => 'bulkwalk', complete => 0, %more };
}

sub run_neighbors {
  my (%args) = @_;
  delete @{ vars() }{qw/device_ports incomplete_walks queued/};
  @row_updates = @port_updates = @warnings = @update_depths = @topology_delete_depths = ();
  @links = @{ $args{links} || [] };

  my $device = App::Netdisco::DB->resultset('Device')->new_result({ %device_cols });
  $device->in_storage(1);
  $device->{_column_data}{since_last_discover} = 0;

  my $ports = FakePorts->new(map { FakePortRow->new(owner => '192.0.2.1', port => $_,
    %{ $args{port_cols}{$_} || {} }) } 'Gi1/1', 'Gi1/2', 'Gi1/3', @{ $args{more_ports} || [] });
  my $peer = bless { ip => '192.0.2.20', ports => FakePorts->new(
    map { FakePortRow->new(owner => '192.0.2.20', port => $_, %{ $args{peer_cols}{$_} || {} }) }
      @{ $args{peer_ports} || ['Gi0/9'] }) }, 'FakePeer';
  # [ device ip, device name, port, its columns ]
  my @others = map { my ($ip, $name, $port, $cols) = @$_;
    FakePortRow->new(owner => $ip, port => $port, %{ $cols || {} },
      device => bless({ ip => $ip, name => $name }, 'FakePeer')) } @{ $args{others} || [] };
  @port_rows = ($ports->all, $peer->ports->all, @others);
  vars->{'device_ports'} = $args{cached_ports} if $args{cached_ports};

  my $fake_snmp = FakeSNMP->new(%base_snmp, %{ $args{snmp} || {} });
  my $pkg = 'App::Netdisco::Worker::Plugin::Discover::Neighbors';

  no strict 'refs';
  local *App::Netdisco::Transport::SNMP::reader_for = sub { return $fake_snmp };
  local *App::Netdisco::DB::Result::Device::ports = sub { return $ports };
  local *App::Netdisco::DB::Result::Device::device_ips
    = sub { return bless { aliases => ['192.0.2.1', '198.51.100.1'] }, 'FakeAliases' };
  local *{"${pkg}::schema"} = sub { return bless {}, 'FakeSchema' };
  local *{"${pkg}::warning"} = sub { push @warnings, @_ };
  local *{"${pkg}::acl_matches"} = sub { $args{disabled} and $_[1] eq 'skip_neighbors' };
  local *{"${pkg}::is_discoverable"} = sub { 1 };
  local *{"${pkg}::jq_insert"} = sub { 1 };
  local *{"${pkg}::get_device"} = sub {
    return ($_[0] eq $device->ip or $_[0] eq ($args{own_alias} || '')) ? $device : $_[0] eq $peer->ip ? $peer
      : bless { ip => $_[0] }, 'FakePeer';
  };

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, device => $device, action => 'discover::neighbors',
  });

  try { MyWorker->new()->run($job) }
  catch { $job->status('error'); $job->log("error running job: $_") };

  return $job;
}

sub status_messages { return join "\n", map { $_->log } @{ $_[0]->_statuslist } }
sub error_messages { return map { $_->log } grep { $_->status eq 'error' } @{ $_[0]->_statuslist } }

sub neighbor_clears { return grep { exists $_->{set}{remote_ip} } @port_updates }
sub manual_resets { return grep { not exists $_->{set}{remote_ip} } @port_updates }

sub discovered_writes {
  return map { $_->[1] } grep { $_->[0] eq '192.0.2.1' and exists $_->[2]{remote_type}
      and ${ $_->[2]{manual_topo} } eq q{false} }
    @row_updates;
}

my $manual_link = { dev1 => '192.0.2.1', port1 => 'Gi1/3', dev2 => '192.0.2.20', port2 => 'Gi0/9' };

subtest 'neighbors__neighbor_left__clears_that_port_only' => sub {
  my $job = run_neighbors();
  is_deeply [discovered_writes()], ['Gi1/1'], 'the reporting port is written';
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  my $sql = $clears[0]{sql};
  like $sql, qr/^UPDATE device_port SET/;
  like $sql, qr/SET is_uplink = \?, remote_id = \?, remote_ip = \?, remote_port = \?, remote_type = \? WHERE/;
  ok +(exists $clears[0]{set}{is_uplink} and not defined $clears[0]{set}{is_uplink}),
    'is_uplink cleared to NULL, as the rebuild left it';
  unlike $sql, qr/SET.*manual_topo.*WHERE/, 'manual_topo not written';
  like $sql, qr/port NOT IN \( \? \)/, 'the written port is kept';
  like $sql, qr/ip = \?/;
  like $sql, qr/remote_ip IS NOT NULL OR remote_port IS NOT NULL OR remote_type IS NOT NULL OR remote_id IS NOT NULL OR is_uplink IS TRUE \)/,
    'only rows not already clear are written';
  is_deeply [ grep { defined } @{ $clears[0]{bind} } ], ['192.0.2.1', 'Gi1/1'],
    'device ip and kept port bound, the cleared values are NULL';
  like status_messages($job), qr/processed 1 neighbors/;
  is scalar @warnings, 0, 'no warning';
};

subtest 'neighbors__manual_topo_port__never_cleared_by_discovered_pass' => sub {
  run_neighbors(links => [$manual_link],
    snmp => { c_if => { '1.1' => 1, '3.1' => 3 },
              c_ip => { '1.1' => '192.0.2.10', '3.1' => '192.0.2.11' } });
  is_deeply [discovered_writes()], ['Gi1/1'], 'the manual port is not overwritten';
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  like $clears[0]{sql}, qr/\(NOT manual_topo\)/, 'manual ports are excluded';
};

subtest 'neighbors__disabled__clears_all_ports_including_manual' => sub {
  my $job = run_neighbors(disabled => 1, links => [$manual_link]);
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  my $sql = $clears[0]{sql};
  like $sql, qr/SET .*manual_topo = false.*WHERE/, 'manual_topo set false';
  unlike $sql, qr/NOT manual_topo/, 'manual ports are included';
  like $sql, qr/is_uplink IS TRUE OR manual_topo/, 'a manual row counts as not clear';
  unlike $sql, qr/port NOT IN/, 'no port is kept';
  is scalar(manual_resets()), 0, 'manual topology is not applied';
  is scalar @row_updates, 0, 'no port row written';
  like status_messages($job), qr/neighbor discovery is disabled/;
};

subtest 'neighbors__disabled_new_port__is_cleared_too' => sub {
  run_neighbors(disabled => 1, cached_ports => { 'Gi1/1' => FakePortRow->new(port => 'Gi1/1') });
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  unlike $clears[0]{sql}, qr/\bport\b/, 'scoped by device, not by the port cache';
  is_deeply [ grep { defined } @{ $clears[0]{bind} } ], ['192.0.2.1'];
};

subtest 'neighbors__no_topo_protocols__clears_non_manual_ports' => sub {
  my $job = run_neighbors(links => [$manual_link], snmp => { has_topo => undef });
  is scalar(manual_resets()), 1, 'manual topology applied first';
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  my $sql = $clears[0]{sql};
  like $sql, qr/\(NOT manual_topo\)/, 'manual links stay';
  unlike $sql, qr/SET .*manual_topo.*WHERE/, 'manual_topo not written';
  unlike $sql, qr/port NOT IN/, 'no port is kept';
  like status_messages($job), qr/processed 0 neighbors/;
};

subtest 'neighbors__incomplete_c_ip__writes_found_clears_nothing' => sub {
  my $job = run_neighbors(snmp => { fail_on_read => { c_ip => outcome('c_ip') } });
  is_deeply [discovered_writes()], ['Gi1/1'], 'the neighbor found is written';
  is scalar(neighbor_clears()), 0, 'nothing cleared';
  is scalar @warnings, 1, 'one warning';
  like $warnings[0], qr/\[192\.0\.2\.1\] neigh - .+incomplete SNMP walk: c_ip /;
  is scalar(error_messages($job)), 0, 'a cut-short walk does not error the job';
  like status_messages($job),
    qr/processed 1 neighbors; \[192\.0\.2\.1\] neigh - .+incomplete SNMP walk: c_ip /,
    'the job log shows clearing was skipped';
  ok !$job->is_cancelled, 'the guard never cancels';
};

for my $method (qw/c_if c_port c_id c_platform c_cap interfaces/) {
  subtest "neighbors__incomplete_${method}__clears_nothing" => sub {
    run_neighbors(snmp => { walk_status => { $method => outcome($method) } });
    is scalar(neighbor_clears()), 0, 'nothing cleared';
    like $warnings[0], qr/incomplete SNMP walk: \Q$method\E /;
  };
}

subtest 'neighbors__incomplete_has_topo__clears_nothing' => sub {
  run_neighbors(snmp => { has_topo => undef,
    fail_on_read => { has_topo => outcome('has_topo') } });
  is scalar(neighbor_clears()), 0, 'nothing cleared';
  is scalar @warnings, 1, 'one warning';
  like $warnings[0], qr/incomplete SNMP walk: has_topo /;
};

subtest 'neighbors__absent_walk__clears_nothing_and_errors_the_job' => sub {
  my $job = run_neighbors(snmp => { walk_status =>
    { c_id => outcome('c_id', reason => 'absent', complete => 1, rows => 0) } });
  is_deeply [discovered_writes()], ['Gi1/1'], 'the neighbor found is written';
  is scalar(neighbor_clears()), 0, 'nothing cleared';
  my @errors = error_messages($job);
  is scalar @errors, 1, 'one error status';
  like $errors[0], qr/neigh .+ netdisco-mibs/;
};

subtest 'neighbors__manual_topo_reset__updates_only_rows_that_change' => sub {
  run_neighbors(links => [$manual_link]);
  my @resets = manual_resets();
  is scalar @resets, 1, 'one reset statement';
  is_deeply [ keys %{ $resets[0]{set} } ], ['manual_topo'];
  like $resets[0]{sql}, qr/^UPDATE device_port SET manual_topo = false WHERE/;
  like $resets[0]{sql}, qr/WHERE .*\bmanual_topo\b/, 'only rows still manual';
  unlike $resets[0]{sql}, qr/NOT manual_topo/;
  like $resets[0]{sql}, qr/port NOT IN \( \? \)/, 'this run\'s manual link port is excluded';
  is_deeply $resets[0]{bind}, ['192.0.2.1', 'Gi1/3'];
  my ($manual) = grep { $_->[1] eq 'Gi1/3' } @row_updates;
  ok $manual, 'the manual link is applied';
  ok ${ $manual->[2]{manual_topo} } eq 'true', 'as manual topology';
  ok vars->{'device_ports'}{'Gi1/3'}->manual_topo, 'the refreshed cache sees it';
};

subtest 'neighbors__manual_topo_reset_no_links__resets_any_still_manual' => sub {
  run_neighbors();
  my @resets = manual_resets();
  is scalar @resets, 1, 'one reset statement';
  like $resets[0]{sql}, qr/WHERE .*\bmanual_topo\b/, 'only rows still manual';
  unlike $resets[0]{sql}, qr/\bport\b/, 'no port excluded';
  is_deeply $resets[0]{bind}, ['192.0.2.1'];
};

subtest 'neighbors__manual_link_peer_port_missing__left_port_reset' => sub {
  run_neighbors(links => [$manual_link], peer_ports => ['Gi0/8']);
  ok !(grep { $_->[1] eq 'Gi1/3' } @row_updates), 'the left update is rolled back';
  my @resets = manual_resets();
  is scalar @resets, 1, 'one reset statement';
  unlike $resets[0]{sql}, qr/\bport\b/, 'the left port is not excluded from the reset';
  is_deeply $resets[0]{bind}, ['192.0.2.1'];
};

subtest 'neighbors__aggregate_master__kept_and_stale_ids_cleared' => sub {
  run_neighbors(more_ports => ['Po1'],
    port_cols => { 'Gi1/1' => { slave_of => 'Po1' }, 'Po1' => { remote_type => 'old', remote_id => 'old' } },
    peer_ports => ['Gi0/1', 'Po9'], peer_cols => { 'Gi0/1' => { slave_of => 'Po9' } },
    snmp => { c_ip => { '1.1' => '192.0.2.20' } });
  my ($master) = grep { $_->[1] eq 'Po1' } @row_updates;
  ok $master, 'the master is written';
  is $master->[2]{remote_ip}, '192.0.2.20';
  is $master->[2]{remote_port}, 'Po9';
  ok +(exists $master->[2]{remote_type} and not defined $master->[2]{remote_type}), 'remote_type cleared';
  ok +(exists $master->[2]{remote_id} and not defined $master->[2]{remote_id}), 'remote_id cleared';
  my @clears = neighbor_clears();
  is scalar @clears, 1, 'one clear statement';
  like $clears[0]{sql}, qr/port NOT IN \( \?, \? \)/;
  is_deeply [ grep { defined } @{ $clears[0]{bind} } ], ['192.0.2.1', 'Gi1/1', 'Po1'],
    'the member and the master are kept';
};

# ExtremeXOS has no logical LAG interface: the load-sharing master 1:53 is a
# physical port with its own LLDP neighbor, and SNMP::Info (3.986001 on) lists
# it as a member of its own LAG, so its slave_of is itself.
# In an MLAG the member 1:54 sees the other core. Copying the member's
# neighbor onto the master replaced the master's own whenever the member's
# entry came later in the loop, so one end of the link went missing.
my %xos_lag = (
  more_ports => ['1:53', '1:54'],
  port_cols  => { '1:53' => { is_master => 1, slave_of => '1:53' },
                  '1:54' => { slave_of => '1:53' } },
  peer_ports => ['Ethernet27/1', 'Port-Channel27'],
  peer_cols  => { 'Ethernet27/1' => { slave_of => 'Port-Channel27' } },
);

sub xos_snmp {
  my ($master_key, $member_key) = @_;
  my %snmp = (interfaces => { 1053 => '1:53', 1054 => '1:54' });
  foreach my $e ([$master_key, 1053, '192.0.2.30', 'core1'], [$member_key, 1054, '192.0.2.20', 'core2']) {
    my ($key, $if, $ip, $id) = @$e;
    next unless defined $key;
    $snmp{c_if}{$key} = $if;
    $snmp{c_ip}{$key} = $ip;
    $snmp{c_port}{$key} = 'Ethernet27/1';
    $snmp{c_id}{$key} = $id;
    $snmp{c_platform}{$key} = 'Arista';
  }
  return \%snmp;
}

sub last_write_to {
  my $port = shift;
  return (reverse grep { $_->[0] eq '192.0.2.1' and $_->[1] eq $port } @row_updates)[0];
}

subtest 'neighbors__physical_lag_master__keeps_its_own_neighbor' => sub {
  # the member's entry sorts after the master's, the order that lost it
  run_neighbors(%xos_lag, snmp => xos_snmp('1.1053.1', '1.1054.1'));
  my $master = last_write_to('1:53');
  is $master->[2]{remote_ip},   '192.0.2.30',   'the master keeps its own neighbor';
  is $master->[2]{remote_port}, 'Ethernet27/1', 'and its own remote port';
  is $master->[2]{remote_id},   'core1',        'and its remote_id';
  is last_write_to('1:54')->[2]{remote_ip}, '192.0.2.20', 'the member keeps its neighbor';
};

subtest 'neighbors__physical_lag_master__same_result_in_either_order' => sub {
  run_neighbors(%xos_lag, snmp => xos_snmp('2.1053.1', '1.1054.1'));
  my $master = last_write_to('1:53');
  is $master->[2]{remote_ip}, '192.0.2.30', 'the master keeps its own neighbor';
  is $master->[2]{remote_id}, 'core1',      'and its remote_id';
};

subtest 'neighbors__physical_lag_master_link_down__filled_from_member' => sub {
  # with no entry of its own, the master still takes its member's neighbor,
  # as XOS reports the LAG's MACs on the master port
  run_neighbors(%xos_lag, snmp => xos_snmp(undef, '1.1054.1'));
  my $master = last_write_to('1:53');
  ok $master, 'the master is written';
  is $master->[2]{remote_ip},   '192.0.2.20',     'from its member';
  is $master->[2]{remote_port}, 'Port-Channel27', 'to the peer LAG';
  my @clears = neighbor_clears();
  is_deeply [ sort grep { defined and $_ ne '192.0.2.1' } @{ $clears[0]{bind} } ], ['1:53', '1:54'],
    'the member and the master are kept';
};

subtest 'neighbors__physical_lag_master_without_slave_of__filled_from_member' => sub {
  # rows stored by an SNMP::Info that left the master out of its own LAG
  run_neighbors(%xos_lag, snmp => xos_snmp(undef, '1.1054.1'),
    port_cols => { %{ $xos_lag{port_cols} }, '1:53' => { is_master => 1 } });
  my $master = last_write_to('1:53');
  ok $master, 'the master is written';
  is $master->[2]{remote_ip}, '192.0.2.20', 'from its member';
};

subtest 'neighbors__lag_master__is_not_logged_as_its_own_member' => sub {
  my @debug;
  no warnings 'redefine';
  local *App::Netdisco::Worker::Plugin::Discover::Neighbors::debug = sub { push @debug, @_ };
  run_neighbors(%xos_lag, snmp => xos_snmp('1.1053.1', '1.1054.1'));
  my @kept = grep { /keeps its own neighbor/ } @debug;
  is scalar @kept, 1, 'one line, for the one member';
  like $kept[0], qr/LAG master 1:53 .+ not that of member 1:54/;
};

subtest 'neighbors__lag_member_in_another_lag__master_not_written' => sub {
  # a slave_of naming a different port still means it is not a master
  run_neighbors(%xos_lag, snmp => xos_snmp(undef, '1.1054.1'),
    port_cols => { %{ $xos_lag{port_cols} }, '1:53' => { slave_of => '1:49' } });
  ok !last_write_to('1:53'), 'left alone';
};

subtest 'neighbors__lag_master_with_manual_link__keeps_it' => sub {
  run_neighbors(%xos_lag, snmp => xos_snmp(undef, '1.1054.1'),
    links => [{ dev1 => '192.0.2.1', port1 => '1:53', dev2 => '192.0.2.20', port2 => 'Port-Channel27' }]);
  my ($row) = grep { $_->{owner} eq '192.0.2.1' and $_->port eq '1:53' } @port_rows;
  ok $row->manual_topo, 'still a manual link';
  is $row->remote_ip, '192.0.2.20', 'to the device it names';
  my @writes = grep { $_->[0] eq '192.0.2.1' and $_->[1] eq '1:53' } @row_updates;
  is scalar @writes, 1, 'written once, by the manual topology';
  is last_write_to('1:54')->[2]{remote_ip}, '192.0.2.20', 'the member is still written';
};

subtest 'neighbors__lag_member_with_two_neighbors__master_gets_matching_port' => sub {
  # the second neighbor is not in Netdisco, so only the first fills the master
  no warnings 'redefine';
  local *FakePeer::in_storage = sub { $_[0]->ip ne '192.0.2.77' };
  run_neighbors(%xos_lag, more_ports => ['1:54', 'Po1'],
    port_cols => { '1:54' => { slave_of => 'Po1' } },
    snmp => { interfaces => { 1054 => '1:54' },
      c_if   => { '1.1054.1' => 1054, '1.1054.2' => 1054 },
      c_ip   => { '1.1054.1' => '192.0.2.20', '1.1054.2' => '192.0.2.77' },
      c_port => { '1.1054.1' => 'Ethernet27/1', '1.1054.2' => 'eth0' } });
  my $master = last_write_to('Po1');
  is $master->[2]{remote_ip},   '192.0.2.20',     'the master takes the known neighbor';
  is $master->[2]{remote_port}, 'Port-Channel27', 'and the LAG of the port that neighbor named';
};

subtest 'neighbors__short_walk_missed_lag_master__keeps_stored_neighbor' => sub {
  my %master = (is_master => 1, slave_of => '1:53', remote_ip => '192.0.2.30');
  run_neighbors(%xos_lag, port_cols => { %{ $xos_lag{port_cols} }, '1:53' => \%master },
    snmp => { %{ xos_snmp(undef, '1.1054.1') }, fail_on_read => { c_ip => outcome('c_ip') } });
  ok !last_write_to('1:53'), 'the master is left alone';
  is last_write_to('1:54')->[2]{remote_ip}, '192.0.2.20', 'the member is still written';
};

# a wrong neighbor stored now would be kept by every later short walk
subtest 'neighbors__first_short_walk_missed_lag_master__not_given_members_neighbor' => sub {
  run_neighbors(%xos_lag,
    snmp => { %{ xos_snmp(undef, '1.1054.1') }, fail_on_read => { c_ip => outcome('c_ip') } });
  ok !last_write_to('1:53'), 'the master is left empty';
  is last_write_to('1:54')->[2]{remote_ip}, '192.0.2.20', 'the member is still written';
};

# an entry with neither an address nor an ID is skipped
sub unusable_master_entry {
  my $snmp = xos_snmp('1.1053.1', '1.1054.1');
  $snmp->{c_ip}{'1.1053.1'} = '0.0.0.0';
  delete $snmp->{c_id}{'1.1053.1'};
  return $snmp;
}

subtest 'neighbors__physical_lag_master_entry_skipped__not_given_members_neighbor' => sub {
  run_neighbors(%xos_lag, snmp => unusable_master_entry());
  ok !last_write_to('1:53'), 'the master has a neighbor, though not one that can be stored';
};

subtest 'neighbors__physical_lag_master_neighbor_without_address__not_given_members_neighbor' => sub {
  # SNMP::Info has no c_ip row for a neighbor with no management address and
  # a chassis ID that is not a MAC address, only the rest of its entry
  my $snmp = xos_snmp('1.1053.1', '1.1054.1');
  delete $snmp->{c_ip}{'1.1053.1'};
  run_neighbors(%xos_lag, snmp => $snmp);
  ok !last_write_to('1:53'), 'the master is left empty';
  is last_write_to('1:54')->[2]{remote_ip}, '192.0.2.20', 'the member is still written';
};

subtest 'neighbors__logical_lag_master_entry_skipped__filled_from_member' => sub {
  # not its own member, so not a physical port with a cable of its own
  run_neighbors(%xos_lag, snmp => unusable_master_entry(),
    port_cols => { %{ $xos_lag{port_cols} }, '1:53' => { is_master => 1 } });
  is last_write_to('1:53')->[2]{remote_ip}, '192.0.2.20', 'from its member, as before';
};

# A neighbor with no management address and a chassis ID that is not a MAC
# address has no c_ip, so it was dropped, and its port had no neighbor though
# the device is known. Now it is matched, and only when the known device has
# the same cable on record from its end: two devices can share a name, and a
# wrong neighbor is worse than none.
{ package FakeLLDP; our @ISA = ('FakeSNMP'); sub hasLLDP { 1 } sub lldp_ipv6 { $_[0]{lldp_ipv6} } }

my $back = { remote_ip => '192.0.2.1', remote_port => 'Gi1/1' };

# what is stored for Gi1/1, where sw-b is heard without an address
sub matched {
  my (%args) = @_;
  my %snmp = (c_ip => {}, c_id => { '1.1' => 'rack 4' }, lldp_rem_sysname => { '1.1' => 'sw-b' },
    c_port => { '1.1' => 'Gi0/1' }, %{ $args{snmp} || {} });
  no warnings 'redefine';
  local *FakeSNMP::new = sub { my ($class, %vals) = @_; return bless { walk_failures => [], %vals }, 'FakeLLDP' };
  run_neighbors(others => [['192.0.2.50', 'sw-b', 'Gi0/1', $back]], %args, snmp => \%snmp);
  my $write = last_write_to($args{port} || 'Gi1/1');
  return $write ? $write->[2]{remote_ip} : undef;
}

subtest 'neighbors__no_address_known_device_has_the_other_end__matched' => sub {
  is matched(), '192.0.2.50', 'by system name';
  my $row = (last_write_to('Gi1/1') || [])->[2] || {};
  is $row->{remote_port}, 'Gi0/1', 'remote port';
  is $row->{remote_id}, 'rack 4', 'the ID is stored as the neighbor gave it';
  is ${ $row->{is_uplink} || \'' }, 'true', 'an uplink';
  is_deeply [ sort grep { defined and $_ ne '192.0.2.1' } @{ (neighbor_clears())[0]{bind} } ], ['Gi1/1'],
    'its port is not cleared';
  ok !vars->{'queued'}, 'nothing is queued';

  is matched(snmp => { lldp_rem_sysname => {}, c_id => { '1.1' => 'sw-b' } }), '192.0.2.50',
    'by chassis ID when it gives no name';
  is matched(snmp => { lldp_rem_sysname => undef, c_id => { '1.1' => 'SW-B' } }), '192.0.2.50',
    'in any case';
  is matched(snmp => { lldp_rem_sysname => {}, lldp_v2_rem_sysname => { '1.1' => 'sw-b' } }), '192.0.2.50',
    'by a system name in LLDP-V2-MIB';
  is matched(others => [['192.0.2.50', 'sw-b', '1', { %$back, descr => 'Gi0/1' }]]), '192.0.2.50',
    'its port by description';
  is matched(own_alias => '198.51.100.1',
      others => [['192.0.2.50', 'sw-b', 'Gi0/1', { %$back, remote_ip => '198.51.100.1' }]]),
    '192.0.2.50', 'it has another of our addresses';
};

subtest 'neighbors__no_address_two_devices_of_one_name__only_the_linked_one' => sub {
  my @twins = (['192.0.2.50', 'sw-b', 'Gi0/1', $back], ['192.0.2.51', 'sw-b', 'Gi0/1', undef]);
  is matched(others => [@twins]), '192.0.2.50', 'the one with the other end';
  is matched(others => [reverse @twins]), '192.0.2.50', 'in either order';
  is matched(others => [$twins[0], ['192.0.2.51', 'sw-b', 'Gi0/1', { %$back, remote_port => 'Gi1/2' }]]),
    '192.0.2.50', 'the other is linked to another of our ports';
  is matched(others => [$twins[0], ['192.0.2.51', 'sw-b', 'Gi0/1', $back]]), undef,
    'both say they have the other end: none';
  is matched(port_cols => { map {( $_ => { descr => 'Ethernet' } )} 'Gi1/1', 'Gi1/2' },
      others => [$twins[0], ['192.0.2.51', 'sw-b', 'Gi0/1', { %$back, remote_port => 'Ethernet' }]]), undef,
    'the other may have it, by a description that two of our ports have: none';
};

subtest 'neighbors__no_address_link_not_proved__not_matched' => sub {
  my %other = (
    'the name alone, one device' => {},
    'linked to another device'   => { %$back, remote_ip => '192.0.2.99' },
    'linked to another of our ports' => { %$back, remote_port => 'Gi1/2' },
    'linked to a port with a longer name' => { %$back, remote_port => 'Gi1/10' },
    'its neighbor port unknown'  => { remote_ip => '192.0.2.1' },
    'an address of ours that belongs to another device' => { %$back, remote_ip => '198.51.100.1' },
  );
  is matched(others => [['192.0.2.50', 'sw-b', 'Gi0/1', $other{$_}]]), undef, $_ for sort keys %other;

  is matched(others => [['192.0.2.50', 'sw-b', 'Gi0/2', $back]]), undef, 'another port of it has the link';
  is matched(port_cols => { map {( $_ => { descr => 'Ethernet' } )} 'Gi1/1', 'Gi1/2' },
      others => [['192.0.2.50', 'sw-b', 'Gi0/1', { %$back, remote_port => 'Ethernet' }]]), undef,
    'linked to a description that two of our ports have';
  foreach my $name ('sw-b.example.com', undef) {
    is matched(others => [['192.0.2.50', $name, 'Gi0/1', $back]]), undef,
      'the device is called '. ($name // 'nothing');
  }
  is matched(snmp => { lldp_rem_sysname => {}, c_id => {} }), undef, 'no name and no ID';
  is matched(snmp => { c_port => {} }), undef, 'no port';
  is matched(snmp => { c_port => { '1.1' => '#' } }), undef, 'a port with no letters';
};

subtest 'neighbors__no_address_port_with_another_neighbor__left_to_it' => sub {
  my %two = (c_if => { '1.1' => 1, '1.2' => 1 }, c_port => { '1.1' => 'Gi0/1', '1.2' => 'eth0' });
  is matched(snmp => { %two, c_ip => { '1.2' => '192.0.2.77' } }), '192.0.2.77', 'the one with an address';
  is matched(snmp => { %two, lldp_ipv6 => { '1.2' => '2001:db8::77' } }), '2001:db8:0:0:0:0:0:77',
    'or an IPv6 address';
  is matched(snmp => { %two, lldp_rem_sysname => { '1.1' => 'sw-b', '1.2' => 'printer' } }),
    '192.0.2.50', 'one that is not known does not stop the match';
  is matched(snmp => { %two, lldp_rem_sysname => { '1.1' => 'sw-b', '1.2' => 'sw-c' } },
      others => [['192.0.2.50', 'sw-b', 'Gi0/1', $back], ['192.0.2.60', 'sw-c', 'eth0', $back]]),
    undef, 'two known devices, as through a hub: none';
};

subtest 'neighbors__no_address_manual_link__kept' => sub {
  matched(links => [{ dev1 => '192.0.2.1', port1 => 'Gi1/1', dev2 => '192.0.2.20', port2 => 'Gi0/9' }]);
  is scalar(discovered_writes()), 0, 'not written';
};

subtest 'neighbors__no_address_short_name_walk__clears_nothing' => sub {
  foreach my $names (qw/lldp_rem_sysname lldp_v2_rem_sysname/) {
    is matched(snmp => { lldp_rem_sysname => {},
      walk_status => { $names => outcome($names) } }), undef, "$names: not matched";
    is scalar(neighbor_clears()), 0, "$names: the stored neighbor stays";
  }
};

subtest 'neighbors__two_manual_links__each_its_own_transaction' => sub {
  my $second_link = { dev1 => '192.0.2.1', port1 => 'Gi1/2', dev2 => '192.0.2.20', port2 => 'Gi0/8' };
  run_neighbors(links => [$manual_link, $second_link], peer_ports => ['Gi0/9', 'Gi0/8']);
  is_deeply [ sort map { $_->[0] } @update_depths ], ['Gi0/8', 'Gi0/9', 'Gi1/2', 'Gi1/3'],
    'both manual links are applied, both sides each';
  is_deeply [ grep { $_->[1] != 1 } @update_depths ], [],
    'no link is written inside another transaction';
  is_deeply \@topology_delete_depths, [0], 'the outdated link delete runs on its own';
  my @resets = manual_resets();
  is scalar @resets, 1, 'one reset statement';
  is $resets[0]{depth}, 0, 'the reset runs on its own';
  is_deeply $resets[0]{bind}, ['192.0.2.1', 'Gi1/2', 'Gi1/3'], 'both own ports are excluded';
};

subtest 'neighbors__neighbor_left__cached_row_cleared_too' => sub {
  run_neighbors(port_cols => { 'Gi1/2' => { remote_ip => '192.0.2.99', remote_port => 'Gi0/2',
    is_uplink => 1 } });
  my $row = vars->{'device_ports'}{'Gi1/2'};
  ok $row, 'the port is cached';
  is $row->remote_ip, undef, 'remote_ip cleared in the cache';
  is $row->remote_port, undef, 'remote_port cleared in the cache';
  is $row->is_uplink, undef, 'is_uplink cleared in the cache';
  is vars->{'device_ports'}{'Gi1/1'}->remote_ip, '192.0.2.10', 'the written port keeps its neighbor';
};

subtest 'neighbors__manual_port__cached_row_kept' => sub {
  run_neighbors(links => [$manual_link]);
  is vars->{'device_ports'}{'Gi1/3'}->remote_ip, '192.0.2.20', 'the manual link stays in the cache';
};

subtest 'neighbors__disabled__cached_manual_row_cleared' => sub {
  my $cached = FakePortRow->new(port => 'Gi1/3', remote_ip => '192.0.2.20', manual_topo => 1);
  run_neighbors(disabled => 1, cached_ports => { 'Gi1/3' => $cached });
  is $cached->remote_ip, undef, 'remote_ip cleared in the cache';
  ok !$cached->manual_topo, 'manual_topo cleared in the cache';
};

done_testing;
