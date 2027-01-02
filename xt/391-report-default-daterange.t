#!/usr/bin/env perl

# IP Inventory and Subnet Utilization search all dates when no date range is
# sent, as from the API. They ended the range on today's date in UTC, and the
# times in the database are local. East of UTC the local date is ahead for part
# of the day, so everything seen since midnight was left out. The web server's
# own date is no better, as the database can be in another time zone.
#
# The API description also gave a range ending on the day the web server
# started, which the API page then filled in for its user.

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

# keeps the end of the range each report asks for
my $end;
{ package FakeSchema;
  sub new { return bless {}, shift } sub resultset { $_[0] }
  sub without_jit { $_[1]->() } sub hri { $_[0] } sub all { () }
  sub ip_inventory { $end = $_[2]->{end}; return $_[0] }
  sub search { $end = $_[2]->{bind}->[2]; return $_[0] }
}
*App::Netdisco::Web::Plugin::Report::IpInventory::schema = sub { FakeSchema->new };
*App::Netdisco::Web::Plugin::Report::SubnetUtilization::schema = sub { FakeSchema->new };

foreach my $report (qw/ipinventory subnets/) {
  $end = undef;
  dancer_response(GET => "/ajax/content/report/$report", { params => { subnet => '10.0.0.0/24' } });
  is $end, '9999-12-31 23:59:59', "${report}__no_daterange__has_no_last_day";
}

my $paths = Dancer::Plugin::Swagger->instance->doc->{paths};
my @dated = grep { ($_->{name} // '') eq 'daterange' }
            map  { @{ $_->{get}->{parameters} || [] } } values %$paths;
is scalar @dated, 3, 'three API calls take a date range';
is scalar(grep { exists $_->{default} } @dated), 0, 'swagger__daterange__names_no_fixed_day';

done_testing;
