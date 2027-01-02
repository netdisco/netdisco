#!/usr/bin/env perl

# The Device Utilization report needs only the time a MAC was last seen on each
# port, but it read every row of the node table whole and sorted the rows of
# each port, to keep the newest. With 2 million nodes that was most of the 2
# seconds the query took. It now takes only the newest time of each port.

use strict;
use warnings;

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB::Result::Virtual::PortUtilization ();

my $sql = App::Netdisco::DB::Result::Virtual::PortUtilization
  ->result_source_instance->view_definition;
like $sql, qr/max\(time_last\) AS time_last FROM node\s+GROUP BY switch, port/,
  'device_utilization__nodes__newest_time_of_each_port';
unlike $sql, qr/DISTINCT ON/, 'device_utilization__nodes__not_the_newest_row';

done_testing;
