#!/usr/bin/env perl

# #1874: an Aruba Instant AP returns a serial number only while it is the
# conductor. field_protection took the missing one for a failed read and
# cancelled every later rediscover. It also got only the address of the device,
# so a rule on os or model matched nothing, and "!os:x" matched no device at all.
#
# Layers come from sysServices. When that answer was lost, discover emptied the
# stored ones, and arpnip and macsuck then refused the device.

use strict; use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Plugin::Discover::Properties ();
use App::Netdisco::Worker::Plugin::Discover::Properties::Tags ();

use Try::Tiny;
use Dancer qw/:moose :script !pass/;

my $CONFIG = config();
$CONFIG->{logger} = 'console';
$CONFIG->{log} = ($ENV{'DANCER_DEBUG'} ? 'debug' : 'error');
Dancer::Logger->init('console', $CONFIG);

{ package MyWorker; use Moo; with 'App::Netdisco::Worker::Runner'; }

config->{'device_auth'} = [{driver => 'snmp'}];
config->{'enable_field_protection'} = 1;
config->{'enable_incomplete_walk_protection'} = 1;
config->{'ignore_deviceports'} = [];     # ditto - avoid its device_ips() DB lookup
config->{'dns'}->{'no'} = ['0.0.0.0/0']; # skip real DNS resolution of the alias worker

package FakeSNMP;
our $AUTOLOAD;
# the port tags worker runs inside discover::properties; its clear writes nothing here
{ package NoopTagsSchema; sub resultset { return $_[0] } sub search { return $_[0] } sub update { return 0 } }

sub new { my ($class, %vals) = @_; return bless { walk_failures => [], %vals }, $class; }
sub walk_failures { $_[0]{walk_failures} }
# as SNMP::Info: reading a leaf can leave an error, and reading the error clears it
sub error { return delete $_[0]{latest_error} }
sub walk_status { $_[0]{walk_status}{$_[1]} }
sub AUTOLOAD {
  my $self = shift;
  (my $method = $AUTOLOAD) =~ s/.*:://;
  return if $method eq 'DESTROY';
  $self->{latest_error} = $self->{errors}{$method} if $self->{errors}{$method};
  return $self->{$method};
}

package FakePortsRS; # stands in for a DBIC ResultSet of DevicePort rows
sub new { my ($class, @rows) = @_; return bless { rows => [@rows] }, $class; }
sub reset { return $_[0] }
sub all { return @{ $_[0]->{rows} } }

package FakeLockedRow; # the device row the ports write locks
sub new { return bless {}, shift }
sub first { return $_[0] }

package FakeSchema;
sub txn_do { my ($self, $code) = @_; return $code->() }
sub resultset { my ($self, $name) = @_; return App::Netdisco::DB->resultset($name) }

package main;

my %base_device_cols = (
  ip => '192.0.2.10', uptime => 900, description => 'desc', name => 'switch1',
  layers => 2, mac => '00:00:00:00:00:01', vendor => 'aruba', os => 'arubaos', os_ver => '1.0',
  model => 'ap615', serial => 'SN1', chassis_id => 'chassis1', contact => '',
  location => 'Room A', num_ports => 1, snmp_class => 'SNMP::Info::Layer2',
  snmp_engineid => '', custom_fields => '{}', snmp_ver => 2,
);

my %base_snmp = (
  vtp_d_name => undef, vtp_d_mode => undef,
  snmp_ver => 2, description => 'desc', uptime => 900, name => 'switch1',
  layers => 2, mac => '00:00:00:00:00:01', vendor => 'aruba', os => 'arubaos', os_ver => '1.0',
  model => 'ap615', serial => 'SN1', serial1 => 'chassis1', contact => '', location => 'Room A',
  ports => 1, class => 'SNMP::Info::Layer2', snmpEngineID => '', id => undef,
  load_uptime => 900,
  interfaces => { 1 => '1' },
  i_type => { 1 => '6' }, i_ignore => {}, i_description => { 1 => 'desc1' },
  i_mtu => { 1 => 1500 }, i_speed => { 1 => '1000000000' }, i_speed_admin => { 1 => '1000000000' },
  i_mac => { 1 => '00:11:22:33:44:55' }, i_up => { 1 => 'up' }, i_up_admin => { 1 => 'up' },
  i_name => { 1 => 'GigabitEthernet1/1' }, i_duplex => { 1 => 'full' }, i_duplex_admin => { 1 => 'full' },
  i_stp_state => { 1 => 'forwarding' }, i_vlan => { 1 => '10' }, i_lastchange => { 1 => 0 },
  agg_ports => {}, i_subinterfaces => {},
);

my %base_old_port = (
  ip => '192.0.2.10', port => '1', descr => 'desc1', up => 'up', up_admin => 'up',
  mac => '00:11:22:33:44:55', speed => '1000000000', speed_admin => '1000000000', mtu => 1500,
  name => 'GigabitEthernet1/1', duplex => 'full', duplex_admin => 'full', stp => 'forwarding',
  type => '6', vlan => '10', pvid => '10', has_subinterfaces => 'false', is_master => 'false',
  slave_of => undef, lastchange => 0, custom_fields => '{}',
);

# runs the real Discover::Properties early phase workers for one device. the
# stored device, the answers and the stored port are the ones above plus %opt
sub run_discover_properties {
  my (%opt) = @_;
  my %device_cols = (%base_device_cols, %{ $opt{'device'}    || {} });
  my %snmp_vals   = (%base_snmp,        %{ $opt{'snmp'}      || {} });
  my %old_port    = (%base_old_port,    %{ $opt{'old_port'}  || {} });

  delete @{ vars() }{qw/device_changed new_device device_ports hook_data timestamp/};

  local $CONFIG->{'field_protection'} = $opt{'protect'} if $opt{'protect'};
  my $asked = 0;

  my $device = App::Netdisco::DB->resultset('Device')->new_result({ %device_cols });
  $device->in_storage(1);

  # a virtual column of with_times(), which this row never went through
  $device->{'_column_data'}{'since_last_discover'} = 0;

  my $fake_snmp = FakeSNMP->new(%snmp_vals);
  my $old_ports_rs = FakePortsRS->new(
    App::Netdisco::DB->resultset('DevicePort')->new_result({ %old_port }),
  );
  my $search = DBIx::Class::ResultSet->can('search');

  local *App::Netdisco::Worker::Plugin::Discover::Properties::_duplicates_of = sub { ++$asked; return () };
  my @ports = ();
  local *App::Netdisco::Transport::SNMP::reader_for = sub { return $fake_snmp };
  local *App::Netdisco::Worker::Plugin::Discover::Properties::Tags::schema
    = sub { return bless {}, 'NoopTagsSchema' };
  local *App::Netdisco::Worker::Plugin::Discover::Properties::schema
    = sub { return bless {}, 'FakeSchema' };
  # a skipped ports write reads the stored rows back as plain hashes
  local *App::Netdisco::DB::Result::Device::ports = sub {
    my ($self, $cond, $attrs) = @_;
    return FakePortsRS->new({ %old_port })
      if $attrs and ($attrs->{result_class} || '') =~ m/HashRefInflator/;
    return $old_ports_rs;
  };
  local *App::Netdisco::DB::Result::Device::device_ips = sub { return FakePortsRS->new };
  no warnings 'once'; # these globs are otherwise never referenced by name
  # the alias and port workers write through these; there is no database to take them
  local *App::Netdisco::DB::Upsert::upsert = sub { push @ports, @{ $_[1] }; return 0 };
  local *App::Netdisco::DB::Upsert::remove_unseen = sub { return 0 };
  local *App::Netdisco::DB::ResultSet::DevicePort::retire_ports = sub { return 0 };
  local *App::Netdisco::DB::ResultSet::Device::search = sub {
    my ($rs, $cond, $attrs) = @_;
    return ($attrs and $attrs->{for}) ? FakeLockedRow->new : $search->(@_);
  };
  local *App::Netdisco::DB::Result::Device::update = sub { return $_[0] };
  local *App::Netdisco::DB::Result::Device::update_or_insert = sub { return $_[0] };

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, device => $device, action => 'discover::properties',
  });

  try { MyWorker->new()->run($job) }
  catch { $job->status('error'); $job->log("error running job: $_") };

  return { status => $job->status, log => $job->log, serial => $device->serial, layers => $device->layers, asked => $asked,
    changed => (vars->{'device_changed'} ? 1 : 0), ports => \@ports };
}

# TESTS ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

my %no_serial = (serial => undef,
  errors => { serial => 'SNMP::Info::_global(aruba_serial_new) NOSUCHOBJECT' });

sub is_cancelled {
  my ($got, $name) = @_;
  is $got->{status}, 'error', "$name: cancelled";
  like $got->{log}, qr/rediscover cancelled: 192\.0\.2\.10 failed to return valid serial/, "$name: says why";
}

subtest 'field_protection__serial_returned__is_stored_and_looked_up' => sub {
  my $got = run_discover_properties(snmp => { serial => 'SN2' });
  is $got->{status}, 'done', 'discover completes' or diag $got->{log};
  is $got->{serial}, 'SN2', 'the new serial number';
  is $got->{asked}, 1, 'duplicates are looked for';
};

subtest 'field_protection__device_has_no_serial_now__keeps_the_stored_one' => sub {
  foreach my $case ([ 'no such object', %no_serial ], [ 'no error', serial => undef ],
                    [ 'SNMPv1', serial => '', errors => { serial =>
                      'SNMP::Info::_global(serial1) (noSuchName) There is no such variable name in this MIB.' } ]) {
    my ($name, %snmp) = @$case;
    my $got = run_discover_properties(snmp => \%snmp);
    is $got->{status}, 'done', "$name: discover completes" or diag $got->{log};
    is $got->{serial}, 'SN1', "$name: the stored serial number is kept";
    is $got->{changed}, 0, "$name: and is not a change for the hook";
    is $got->{asked}, 0, "$name: and does not identify duplicates";
  }
};

subtest 'field_protection__serial_read_failed__cancels' => sub {
  is_cancelled(run_discover_properties(snmp => { serial => undef,
    errors => { serial => 'SNMP::Info::_global(serial1) Timeout' } }), 'timeout');

  my $failure = { method => 'e_serial', leaf => 'ENTITY-MIB::entPhysicalSerialNum', reason => 'timeout',
                  rows => 0, walk => 'bulkwalk', complete => 0 };
  is_cancelled(run_discover_properties(snmp => { %no_serial, walk_failures => [ $failure ] }), 'short walk');
};

subtest 'field_protection__error_of_an_earlier_read__does_not_count' => sub {
  my $got = run_discover_properties(snmp => { serial => undef,
    errors => { map {($_ => 'Timeout')} qw/name os description uptime/ } });
  is $got->{status}, 'done', 'discover completes' or diag $got->{log};
};

subtest 'field_protection__no_serial_and_looks_like_another_device__cancels' => sub {
  is_cancelled(run_discover_properties(snmp => { %no_serial, @$_ }), "other $$_[0]")
    for [ vendor => 'cisco' ], [ model => 'ap734' ], [ class => 'SNMP::Info::Layer3' ],
        [ mac => '00:00:00:00:00:02' ];
};

subtest 'field_protection__mac_unknown_or_in_capitals__is_not_another_device' => sub {
  foreach my $case ([ 'none now', {}, { mac => undef } ], [ 'none before', { mac => undef }, {} ],
                    [ 'capitals', { mac => '00:00:00:00:00:ab' }, { mac => '00:00:00:00:00:AB' } ]) {
    my ($name, $device, $snmp) = @$case;
    my $got = run_discover_properties(device => $device, snmp => { %no_serial, %$snmp });
    is $got->{status}, 'done', "$name: discover completes" or diag $got->{log};
    is $got->{serial}, 'SN1', "$name: the stored serial number is kept";
  }
};

subtest 'field_protection__device_never_had_a_serial__completes' => sub {
  my $got = run_discover_properties(device => { serial => '' }, snmp => { %no_serial });
  is $got->{status}, 'done', 'discover completes' or diag $got->{log};
  is $got->{serial}, '', 'still none';
};

subtest 'field_protection__rule_on_a_device_property__matches_the_device' => sub {
  my %timeout = (serial => undef, errors => { serial => 'Timeout' });
  my $with = sub { return run_discover_properties(snmp => { %timeout }, protect => { device => { serial => [@_] } }) };

  is_cancelled($with->('!os:ios'), 'not the excluded os');
  is_cancelled($with->('os:arubaos'), 'the named os');
  is_cancelled($with->('op:and', 'os:arubaos', 'model:ap.*'), 'os and model');
  is_cancelled($with->('192.0.2.0/24'), 'its range');

  foreach my $rule ('!os:arubaos', '!model:ap.*', 'os:ios', '!192.0.2.0/24') {
    my $got = $with->($rule);
    is $got->{status}, 'done', "$rule: not protected" or diag $got->{log};
    is $got->{serial}, '', "$rule: so the serial number is emptied";
  }
};

subtest 'field_protection__port_rule_on_a_device_property__matches_the_device' => sub {
  my $name_after = sub {
    my $got = run_discover_properties(old_port => { name => 'uplink' }, snmp => { i_name => {} },
      protect => { device_port => { name => [@_] } });
    is $got->{status}, 'done', "@_: discover completes" or diag $got->{log};
    my ($port) = grep { ref $_ eq 'HASH' and ($_->{port} // '') eq '1' and exists $_->{name} } @{ $got->{ports} };
    return ($port || {})->{name};
  };
  is $name_after->('!os:ios'), 'uplink', 'protected: the stored name is kept';
  isnt $name_after->('!os:arubaos') // '', 'uplink', 'not protected';
};

subtest 'layers__no_answer__keeps_the_stored_ones' => sub {
  foreach my $case ([ 'undefined', layers => undef ], [ 'empty', layers => '' ],
                    [ 'timeout', layers => undef, errors => { layers => 'Timeout' } ]) {
    my ($name, %snmp) = @$case;
    my $got = run_discover_properties(device => { layers => '00000110' }, snmp => \%snmp);
    is $got->{status}, 'done', "$name: discover completes" or diag $got->{log};
    is $got->{layers}, '00000110', "$name: the stored layers are kept";
    is $got->{changed}, 0, "$name: and are not a change for the hook";
  }
};

subtest 'layers__field_protection_off__keeps_the_stored_ones' => sub {
  local $CONFIG->{'enable_field_protection'} = 0;
  my $got = run_discover_properties(device => { layers => '00000110' }, snmp => { layers => undef });
  is $got->{layers}, '00000110', 'kept';
};

subtest 'layers__answered__are_stored' => sub {
  foreach my $new ('00000010', '00000000') {
    my $got = run_discover_properties(device => { layers => '00000110' }, snmp => { layers => $new });
    is $got->{layers}, $new, "$new replaces the stored ones";
  }
  foreach my $lost (undef, '') {
    my $got = run_discover_properties(device => { layers => $lost }, snmp => { layers => '00000110' });
    is $got->{layers}, '00000110', 'and layers lost before come back';
  }
};

subtest 'layers__no_answer_and_none_stored__completes' => sub {
  my $got = run_discover_properties(device => { layers => undef }, snmp => { layers => undef });
  is $got->{status}, 'done', 'discover completes' or diag $got->{log};
  ok !length($got->{layers} // ''), 'still none';
};

subtest 'layers__no_answer_and_looks_like_another_device__are_emptied' => sub {
  foreach my $other ([ vendor => 'cisco' ], [ model => 'ap734' ], [ class => 'SNMP::Info::Layer3' ],
                     [ mac => '00:00:00:00:00:02' ]) {
    my $got = run_discover_properties(device => { layers => '00000110' }, snmp => { layers => undef, @$other });
    ok !length($got->{layers} // ''), "other $$other[0]: not taken from the device before";
  }
};

done_testing;
