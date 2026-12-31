#!/usr/bin/env perl

# Orphaned Devices visits each device once.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use Dancer::Test;

setting('no_auth' => 1);
config->{logger} = 'null';
no warnings qw/once redefine/; # Dancer turned them on again
*Dancer::Plugin::Auth::Extensible::user_roles = sub { return wantarray ? ('admin') : ['admin'] };

{ package FakeSchema;
  our @rows;
  sub new { return bless {}, shift } sub resultset { $_[0]->{name} = $_[1]; return $_[0] }
  sub search { $_[0] } sub order_by { $_[0] } sub hri { $_[0] }
  sub all { return $_[0]->{name} =~ m/UndirEdges|undir/i ? @rows : () }
}
*App::Netdisco::Web::Plugin::AdminTask::OrphanedDevices::schema = sub { FakeSchema->new };

my %seen;
*App::Netdisco::Web::Plugin::AdminTask::OrphanedDevices::template
  = sub { $seen{graphs} = $_[1]->{graphs}; return 'shown' };

# 40 layers of 3 devices, each linked to all 3 of the next layer, and a pair
my @layer = map { my $l = $_; [ map { "10.0.$l.$_" } 1 .. 3 ] } 0 .. 39;
my %links;
foreach my $l (0 .. 38) {
  foreach my $from (@{ $layer[$l] }) {
    foreach my $to (@{ $layer[$l + 1] }) { push @{ $links{$from} }, $to; push @{ $links{$to} }, $from }
  }
}
@links{'10.9.0.1', '10.9.0.2'} = (['10.9.0.2'], ['10.9.0.1']);
@FakeSchema::rows = map {{ left_ip => $_, links => $links{$_}, device => { ip => $_ } }} sort keys %links;

{
  local $SIG{ALRM} = sub { die "too slow\n" };
  alarm 20;
  eval { dancer_response(GET => '/ajax/content/admin/orphaned') };
  alarm 0;
}
is_deeply [ map { scalar @$_ } @{ $seen{graphs} || [] } ], [120, 2],
  'orphanedDevices__many_paths_to_each_device__finds_both_graphs_promptly';

done_testing;
