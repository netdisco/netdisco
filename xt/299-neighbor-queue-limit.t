#!/usr/bin/env perl

# The three workers that queue neighbors share one limit for each device and run.
# Addresses that are waiting do not count, so that later runs get further.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::DB::Result::Virtual::TastyJobs;
use App::Netdisco::Util::DiscoverQueue 'queue_neighbor';
use Dancer qw/:script !pass/;
use File::Slurper 'read_text';

config->{logger} = 'null';
is setting('neighbor_queue_limit'), 500, 'neighbor_queue_limit__as_shipped__is_500';

{ package FakeDevice; sub new { bless { ip => $_[1] }, $_[0] } sub ip { $_[0]{ip} } }

my (@queued, @waiting, @warnings);
no warnings 'redefine';
*App::Netdisco::Util::DiscoverQueue::jq_insert  = sub { push @queued, $_[0]; push @waiting, $_[0]{device} };
*App::Netdisco::Util::DiscoverQueue::jq_waiting = sub { return @waiting };
*App::Netdisco::Util::DiscoverQueue::warning    = sub { push @warnings, $_[0] };

my $switch = FakeDevice->new('192.0.2.1');
my @neighbors = map { "198.51.100.$_" } 1 .. 7;

sub run_for {
  my ($device, @addresses) = @_;
  delete vars->{neighbor_queue}->{ $device->ip };
  @queued = @warnings = ();
  return [grep { queue_neighbor($device, $_) } @addresses];
}

config->{neighbor_queue_limit} = 3;
is_deeply run_for($switch, @neighbors), [@neighbors[0 .. 2]],
  'queue_neighbor__over_the_limit__queues_up_to_it';
is_deeply \@queued, [map {{ device => $_, action => 'discover' }} @neighbors[0 .. 2]],
  'queue_neighbor__over_the_limit__inserts_only_those';
is scalar @warnings, 1, 'queue_neighbor__over_the_limit__warns_once';
like $warnings[0], qr/192\.0\.2\.1.*over 3 new neighbors.*neighbor_queue_limit/,
  'queue_neighbor__over_the_limit__names_the_device_and_the_setting';

is_deeply run_for($switch, @neighbors), [@neighbors[3 .. 5]],
  'queue_neighbor__next_run_with_first_ones_waiting__gets_to_the_next';
is_deeply run_for($switch, @neighbors), [$neighbors[6]],
  'queue_neighbor__third_run__gets_to_the_last';
is_deeply \@warnings, [], 'queue_neighbor__within_the_limit__is_silent';

@waiting = ();
ok queue_neighbor(FakeDevice->new('192.0.2.2'), $neighbors[0]),
  'queue_neighbor__other_device__has_its_own_count';

@waiting = ('2001:db8::1');
is_deeply run_for($switch, '2001:0DB8:0:0:0:0:0:1'), [],
  'queue_neighbor__waiting_address_in_other_spelling__is_not_queued';

@waiting = ();
config->{neighbor_queue_limit} = 0;
is scalar @{ run_for($switch, @neighbors) }, 7, 'queue_neighbor__zero__is_no_limit';

@waiting = ();
delete vars->{neighbor_queue};
@queued = ();
queue_neighbor($switch, $neighbors[0], { device_key => 'sw7' });
is_deeply \@queued, [{ device => $neighbors[0], action => 'discover', device_key => 'sw7' }],
  'queue_neighbor__device_key__is_kept';

# every worker that queues neighbors goes through it
foreach my $worker (qw{Neighbors NextHopNeighbors Neighbors/DOCSIS}) {
  my $source = read_text("lib/App/Netdisco/Worker/Plugin/Discover/$worker.pm");
  like $source, qr/\bqueue_neighbor\(/, "${worker}__source__uses_queue_neighbor";
  unlike $source, qr/\bjq_insert\b/, "${worker}__source__does_not_queue_by_itself";
}

# the order itself needs PostgreSQL
my $sql = App::Netdisco::DB::Result::Virtual::TastyJobs->result_source_instance->view_definition;
like $sql, qr/ORDER\ BY\ job_priority\ DESC,\s+CASE\ WHEN\ my_jobs\.username\ IS\ NULL
              .*NOT\ EXISTS\ \(SELECT\ 1\ FROM\ device\ .*WHEN\ ds\.deferrals\ >\ 0.*END,\s+ds\.deferrals/xs,
  'tasty_jobs__order__has_unknown_devices_between_known_and_silent_ones';
is scalar(() = $sql =~ m/\?/g), 8, 'tasty_jobs__binds__are_the_eight_that_jq_getsome_gives';

done_testing;
