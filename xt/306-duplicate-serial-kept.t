#!/usr/bin/env perl

# delete_duplicate_serials removes a record only when the vendor and model match too,
# and the device there no longer answers.

use strict;
use warnings;
no warnings qw/once redefine/;

our ($now, $takes);
BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; *CORE::GLOBAL::time = sub { return $now // CORE::time() } }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job ();
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Runner ();
use App::Netdisco::Worker::Plugin::Discover::Properties ();
use Dancer qw/:script !pass/;

no warnings 'redefine'; # Dancer turns every warning back on
config->{logger} = 'null';

{ package FakeDevice;
  sub new { my ($class, %is) = @_; return bless { vendor => 'cisco', model => '9300', serial => 'S1', %is }, $class }
  for my $name (qw/ip vendor model serial is_pseudo/) { no strict 'refs'; *$name = sub { $_[0]{$name} } }
  package FakeDevices;
  sub resultset { return $_[0] }
  sub search { $_[0]{asked} = $_[1]; return $_[0] }
  sub all { return @{ $_[0]{found} } }
}

my ($devices, %answers, %lists, @tested, $offered, %forbidden);
($now, $takes) = (1000, 0);
*App::Netdisco::Worker::Plugin::Discover::Properties::schema = sub { return $devices };
*App::Netdisco::Worker::Plugin::Discover::Properties::has_address
  = sub { my ($device, $ip) = @_; return $lists{ $device->ip }{$ip} };
*App::Netdisco::Transport::SNMP::test_connection
  = sub { $now += $takes; my (undef, $ip, undef, $auth) = @_; push @tested, $ip; $offered = $auth; return $answers{$ip} };

*App::Netdisco::Worker::Plugin::Discover::Properties::is_discoverable = sub { return !$forbidden{ $_[0]->ip } };
config->{device_auth} = [{ tag => 'any', driver => 'snmp' }];

my $device = FakeDevice->new(ip => '192.0.2.1');

sub duplicates {
  $devices = bless { found => [@_] }, 'FakeDevices';
  @tested = ();
  return join ' ', map { $_->ip }
    App::Netdisco::Worker::Plugin::Discover::Properties::_duplicates_of($device);
}

my $other = FakeDevice->new(ip => '192.0.2.9');

config->{delete_duplicate_serials} = 0;
is duplicates($other), '', 'duplicates_of__setting_off__is_empty';
is $devices->{asked}, undef, 'duplicates_of__setting_off__does_not_look';

config->{delete_duplicate_serials} = 1;
is duplicates($other), '192.0.2.9', 'duplicates_of__silent_device__is_a_duplicate';
is_deeply $devices->{asked},
  { ip => { '!=' => '192.0.2.1' }, serial => 'S1', vendor => 'cisco', model => '9300' },
  'duplicates_of__search__needs_the_same_vendor_and_model';

%answers = ('192.0.2.9' => 1);
is duplicates($other), '', 'duplicates_of__device_that_answers__is_kept';

%lists = ('192.0.2.9' => { '192.0.2.1' => 1 });
is duplicates($other), '192.0.2.9', 'duplicates_of__answers_and_lists_this_address__is_a_duplicate';
is_deeply \@tested, [], 'duplicates_of__lists_this_address__is_not_contacted';
%lists = ();

%answers = ();
is duplicates(FakeDevice->new(ip => '192.0.2.8', is_pseudo => 1)), '',
  'duplicates_of__pseudo_device__is_kept_as_nothing_can_answer';

is duplicates($other, FakeDevice->new(ip => '192.0.2.7')), '192.0.2.9 192.0.2.7',
  'duplicates_of__two__finds_both';

# a job holds only the credentials for its own device
{
  local $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH = [
    { tag => 'mine', driver => 'snmp' }, { tag => 'theirs', driver => 'snmp' }, { tag => 'ssh', driver => 'cli' },
    { tag => 'macs', driver => 'snmp', action => 'macsuck' }, { tag => 'theirs_only', driver => 'snmp', only => ['192.0.2.9'] }];
  config->{device_auth} = [{ tag => 'mine', driver => 'snmp' }];
  duplicates($other);
  is_deeply [map { $_->{tag} } @$offered], [qw/mine theirs theirs_only/],
    'duplicates_of__test__has_the_credentials_for_the_other_device';
}

%forbidden = ('192.0.2.9' => 1);
is duplicates($other), '', 'duplicates_of__other_not_discoverable_from_here__is_kept';
%forbidden = ();

config->{device_auth} = [{ tag => 'x', driver => 'snmp', only => ['198.51.100.0/24'] }];
is duplicates($other), '', 'duplicates_of__no_credentials_for_the_other__is_kept';
config->{device_auth} = [{ tag => 'any', driver => 'snmp' }];

$takes = 61;
is duplicates(map { FakeDevice->new(ip => "192.0.2.$_") } 5 .. 7), '192.0.2.5',
  'duplicates_of__slow_test__leaves_the_rest_for_the_next_discover';
$takes = 0;

sub source { open my $fh, '<', $_[0] or die "$_[0]: $!"; local $/; return scalar <$fh> }
my $properties = source('lib/App/Netdisco/Worker/Plugin/Discover/Properties.pm');
like $properties, qr/my \@duplicates = \(\$serial_kept \? \(\) : _duplicates_of\(\$device\)\);\s+schema\('netdisco'\)->txn_do/,
  'properties_worker__source__tests_before_the_transaction';
like $properties, qr/->delete\(\{ archive_nodes => 1 \}\) for \@duplicates;/,
  'properties_worker__source__deletes_them_and_archives_nodes';

{ package MyWorker; use Moo; with 'App::Netdisco::Worker::Runner';
  our $seen;
  sub run_workers { $seen ||= [map { $_->{tag} } @{ $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH || [] }] }
}
{
  local *App::Netdisco::Backend::Job::apply_config_overrides = sub { };
  config->{device_auth} = [{ tag => 'mine', driver => 'snmp' }, { tag => 'theirs', driver => 'snmp', only => ['192.0.2.9'] }];
  my $job = App::Netdisco::Backend::Job->new({ job => 0, action => 'pingsweep', device => '192.0.2.1' }); # does not look for the device
  MyWorker->new->run($job);
  is_deeply $MyWorker::seen, [qw/mine theirs/], 'runner__while_a_job_runs__keeps_all_of_device_auth';
  is $App::Netdisco::Worker::Runner::UNREDUCED_DEVICE_AUTH, undef, 'runner__after_the_job__lets_go_of_it';
}

$device->{serial} = '';
is duplicates($other), '', 'duplicates_of__no_serial__is_empty';

done_testing;
