#!/usr/bin/env perl

use strict; use warnings;

# Discover queues a macsuck and an arpnip for every new device, through two
# built-in new_device hooks (#1040). A device with neither layer 2 nor layer 3
# in sysServices got both as well: every backend denied them, so they stayed
# queued and never ran. The hooks must queue only what the device can do, and
# still honor force_macsuck, force_arpnip and ignore_layers, which let an
# action run without its layer.

BEGIN {
  $ENV{DANCER_ENVDIR} = '/dev/null';
  # the hooks are built when the configuration loads. force_macsuck is a bare
  # value and force_arpnip holds op:and, the two forms easy to get wrong
  $ENV{NETDISCO_WITH_CONFIGURATION} = '{"force_macsuck":"192.0.2.50",'
    .'"force_arpnip":["op:and","192.0.2.0/24","vendor:forced"],'
    .'"ignore_layers":["192.0.2.70"]}';
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Worker::Plugin::Discover::Hooks ();
use aliased 'App::Netdisco::Worker::Status';

use Dancer qw/:moose :script !pass/;

set logger => 'null';

my ($worker) = grep { ref }
  @{ vars->{'workers'}{'discover'}{'late'}{'hooks'}{0} || [] };
$worker or BAIL_OUT('cannot find the discover hooks worker');

# the actions the real hooks worker queues for a device
sub queued {
  my ($new, %cols) = @_;
  my $device = App::Netdisco::DB->resultset('Device')
    ->new_result({ ip => '192.0.2.1', vendor => 'test', %cols });

  my @cmds = ();
  no warnings qw/once redefine/;
  local *App::Netdisco::Worker::Plugin::Discover::Hooks::queue_hook
    = sub { push @cmds, $_[1]->{'with'}->{'cmd'}; return 1 };

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, action => 'discover', device => $device });
  $job->enter_phase('main');
  $job->add_status( Status->done('discovered') );
  var(new_device => $new);
  $worker->($job);

  return join ',', sort map { m/\] (macsuck|arpnip) / ? $1 : 'other' } @cmds;
}

is queued(1, layers => '01001000'), '',
  'newDevice__no_layer_2_or_3__nothing_queued';
is queued(1, layers => undef), '',
  'newDevice__layers_unknown__nothing_queued';
is queued(1, layers => '00000010'), 'macsuck',
  'newDevice__layer_2_only__macsuck_queued';
is queued(1, layers => '00000100'), 'arpnip',
  'newDevice__layer_3_only__arpnip_queued';
is queued(1, layers => '01001110'), 'arpnip,macsuck',
  'newDevice__layers_2_and_3__both_queued';

is queued(1, layers => '01001000', ip => '192.0.2.50'), 'macsuck',
  'newDevice__force_macsuck_bare_value__macsuck_queued';
is queued(1, layers => '01001000', vendor => 'forced'), 'arpnip',
  'newDevice__force_arpnip_every_rule_matches__arpnip_queued';
is queued(1, layers => '00000100', ip => '198.51.100.1'), 'arpnip',
  'newDevice__layer_3_and_force_arpnip_op_and_not_met__arpnip_queued';
is queued(1, layers => '01001000', ip => '192.0.2.70'), 'arpnip,macsuck',
  'newDevice__ignore_layers__both_queued';

is queued(0, layers => '01001110'), '',
  'knownDevice__layers_2_and_3__nothing_queued';

done_testing;
