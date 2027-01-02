#!/usr/bin/env perl

# The quick attempt (snmp_fast_connect_timeout, 0.2s, no retry) also chose the
# SNMP::Info class. A device that answered later than that was stored with a
# generic class, without its neighbors or serial, and could keep that class.
# The quick attempt may only find the credentials: what it did not hear in time
# is asked again with snmptimeout and snmpretries before a class is chosen.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Transport::SNMP ();
use Dancer qw/:moose :script !pass/;

no warnings qw/once redefine/;

my $QUICK  = 200_000;
my $NORMAL = 3_000_000;

# microseconds until each answer arrives; undef is an object it does not have
my (%delay, @opened, @asked);

sub answer {
  my ($self, $name, $value) = @_;
  return $self->{seen}->{$name} if exists $self->{seen}->{$name};
  push @asked, "$name:$self->{Timeout}";
  $self->{seen}->{$name} = undef;
  $self->{error} = undef;
  if (not defined $delay{$name}) {
    $self->{error} = "SNMP::Info::_global($name) NOSUCHOBJECT";
    return;
  }
  if ($delay{$name} > $self->{Timeout}) {
    $self->{error} = "SNMP::Info::_global($name) Timeout";
    return;
  }
  return $self->{seen}->{$name} = $value;
}

*SNMP::Info::new = sub {
  my ($class, %args) = @_;
  push @opened, "$class:$args{Timeout}:$args{Retries}";
  return bless {%args, seen => {}}, $class;
};
*SNMP::Info::uptime         = sub { answer($_[0], 'uptime', 100) };
*SNMP::Info::hrSystemUptime = sub { answer($_[0], 'hrSystemUptime', 100) };
*SNMP::Info::sysUpTime      = sub { answer($_[0], 'sysUpTime', 100) };
*SNMP::Info::layers         = sub { answer($_[0], 'layers', '00000110') };
*SNMP::Info::description    = sub { answer($_[0], 'description', 'a switch') };
*SNMP::Info::id             = sub { answer($_[0], 'id', '.1.3.6.1.4.1.9') };
*SNMP::Info::error    = sub { my $e = $_[0]->{error}; $_[0]->{error} = undef unless $_[1]; $e };
*SNMP::Info::class    = sub { ref $_[0] };
*SNMP::Info::offline  = sub { $_[0]->{Offline} };
*SNMP::Info::cache    = sub { {} };
*SNMP::Info::snmp_ver = sub { $_[0]->{Version} };
*SNMP::Info::device_type = sub {
  my $self = shift;
  my ($layers, $description) = ($self->layers, $self->description);
  return unless defined $layers or defined $description;
  return defined $self->id ? 'TestRightClass' : 'TestGenericClass';
};
@TestRightClass::ISA = @TestGenericClass::ISA = @TestWrongClass::ISA = ('SNMP::Info');
$INC{"$_.pm"} = __FILE__ for qw/TestRightClass TestGenericClass TestWrongClass/;

{ package FakeCommunity; sub snmp_auth_tag_read { 'two' } }

sub connect_to {
  my (%opt) = @_;
  %delay = ((map { $_ => 1_000 }
    qw/uptime hrSystemUptime sysUpTime layers description id/), %{ $opt{delay} || {} });
  @opened = @asked = ();

  local *App::Netdisco::Transport::SNMP::load_cache_for_device = sub { {} };
  local *App::Netdisco::Transport::SNMP::get_communities
    = sub { ({ read => 1, community => 'secret', tag => 'two' }) };
  local *App::Netdisco::DB::Result::Device::in_storage = sub { $opt{stored_class} ? 1 : 0 };
  local *App::Netdisco::DB::Result::Device::community  = sub { bless {}, 'FakeCommunity' };
  local *App::Netdisco::DB::Result::Device::update     = sub { 1 };
  local *App::Netdisco::DB::Result::Device::update_or_create_related = sub { 1 };
  local config->{'snmp_try_slow_connect'} = ($opt{slow_round} ? 1 : 0);
  local config->{'snmp_fast_connect_timeout'} = $QUICK;
  local config->{'snmptimeout'} = $NORMAL;
  local config->{'snmpretries'} = 2;

  return App::Netdisco::Transport::SNMP::_snmp_connect_generic('read',
    App::Netdisco::DB->resultset('Device')->new_result({
      ip => '192.0.2.1', snmp_class => $opt{stored_class},
    }), $opt{useclass});
}

foreach my $stored (undef, 'TestRightClass', 'TestWrongClass', 'TestGenericClass', 'SNMP::Info') {
  my $what = ($stored ? "stored_as_$stored" : 'new_device');

  foreach my $late ('id', 'description', 'layers') {
    my $snmp = connect_to(stored_class => $stored, delay => { $late => 400_000 });
    is ref $snmp, 'TestRightClass', "snmpConnect__${what}_${late}_after_quick_timeout__right_class";
  }

  my $snmp = connect_to(stored_class => $stored,
    delay => { id => 400_000, description => 400_000 });
  is ref $snmp, 'TestRightClass', "snmpConnect__${what}_only_layers_in_time__right_class";
  is $snmp->{Timeout}, $NORMAL, "snmpConnect__${what}__returns_a_session_with_the_normal_timeout";
  is $snmp->{Retries}, 2, "snmpConnect__${what}__returns_a_session_with_the_normal_retries";
  is_deeply $snmp->{seen}, {}, "snmpConnect__${what}__returns_a_session_that_has_read_nothing";
}

subtest 'snmpConnect__every_answer_in_time__asks_nothing_twice' => sub {
  is ref connect_to(stored_class => 'TestRightClass'), 'TestRightClass';
  is_deeply [ grep { m/:$NORMAL$/ } @asked ], [], 'no request on a normal session';
  is_deeply \@opened, ["TestRightClass:$QUICK:0", "TestRightClass:$NORMAL:2"], 'one session of each';
};

subtest 'snmpConnect__device_has_no_sysObjectID__class_from_what_it_has' => sub {
  is ref connect_to(delay => { id => undef }), 'TestGenericClass', 'a missing object is not a timeout';
};

subtest 'snmpConnect__id_never_answers__no_class_is_guessed' => sub {
  is connect_to(delay => { id => 99_000_000 }), undef, 'new device: the attempt fails';
  is connect_to(delay => { id => 99_000_000 }, stored_class => 'TestRightClass'), undef,
    'stored device: the attempt fails';
};

subtest 'snmpConnect__class_given_by_the_caller__is_used' => sub {
  is ref connect_to(useclass => 'TestWrongClass', delay => { id => 400_000 }), 'TestWrongClass';
};

done_testing;
