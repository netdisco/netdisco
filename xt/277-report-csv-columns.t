#!/usr/bin/env perl

# Template Toolkit reads a key a row does not have as an empty string, so a CSV
# template that misspells one writes an empty cell and no error. Half Duplex
# never showed a DNS name, Port Name was always empty in the AP radio report,
# and a device with no DNS or name had no label in the Port SSID report. The
# SSID summary left out Broadcast, which its rows are grouped by, so an SSID that
# some radios hide and others broadcast was two lines with no reason given.
#
# CI has no database, so each route runs against a schema that cannot connect,
# as in xt/250. The rows hold only what the route's own query selects, each
# value being the name it is selected as, so a cell is filled only if the
# template asks for something the query has.

use strict;
use warnings;

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';

    require DBI;
    no warnings 'redefine';
    *DBI::connect = sub { die "this test uses no database\n" };
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use Text::CSV ();

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer qw/:syntax :tests/;
use Dancer::Test;

setting('no_auth' => 1);
config->{logger} = 'null';

my $schema = do {
  local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
  my $s = App::Netdisco::DB->clone;
  $s->storage_type('::DBI::Pg');
  $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
  $s;
};

{
  no strict 'refs';
  no warnings qw/once redefine/;
  *{"App::Netdisco::Web::Plugin::Report::${_}::schema"} = sub { $schema }
    for qw/HalfDuplex ApRadioChannelPower PortSsid SsidInventory/;
}

# one row in the shape hri gives it, "device.dns" being a key of a hash in
# "device", which replaces a column of that name as "port" has; $given replaces
# a value, where the key is one the query selects
sub row_from {
  my ($rs, $given) = @_;
  my (%row, %related);
  foreach my $as (@{ $rs->_resolved_attrs->{as} }) {
    my $value = (exists $given->{$as} ? $given->{$as} : $as);
    my ($key, $relation) = reverse split /\./, $as;
    $relation ? ($related{$relation}->{$key} = $value) : ($row{$key} = $value);
  }
  return { %row, %related };
}

# the lines of a report's CSV, a row for each of @given
sub csv_lines {
  my ($report, $params, @given) = @_;
  no warnings 'redefine';
  local *DBIx::Class::ResultSet::all = sub { my $rs = shift; map { row_from($rs, $_) } @given };
  local $ENV{HTTP_X_REQUESTED_WITH};
  my $r = dancer_response(GET => "/ajax/content/report/$report", { params => $params });
  is $r->status, 200, 'answers';
  my $parser = Text::CSV->new({ binary => 1 });
  return [ map { $parser->parse($_) or die $parser->error_diag; [ $parser->fields ] }
           grep { length } split /\r?\n/, $r->content ];
}

my %NO_NAMES = ('device.dns' => undef, 'device.name' => undef);

subtest 'halfduplex__device__is_labeled_by_dns_then_name_then_address' => sub {
  is_deeply csv_lines('halfduplex', {}, {}, { 'device.dns' => undef }, \%NO_NAMES), [
    [qw/Device Port Description Duplex/],
    [qw/device.dns port name Duplex/],
    [qw/device.name port name Duplex/],
    [qw/ip port name Duplex/],
  ];
};

subtest 'apradiochannelpower__every_column__is_filled' => sub {
  is_deeply csv_lines('apradiochannelpower', {}, {}), [
    [ 'Device', 'Model', 'Device Location', 'Port', ' Port Name',
      'Port Description', 'Channel', 'Tx Power mW', 'Tx Power dBm' ],
    [qw/dns model location port port_name descr channel power power2/],
  ];
};

# the same query and template serve both reports
foreach my $report (qw/portssid ssidinventory/) {
  subtest "${report}__summary__has_broadcast_after_the_columns_it_had" => sub {
    is_deeply csv_lines($report, {}, { broadcast => 1 }, { broadcast => 0 }), [
      [qw/SSID Count Broadcast/],
      [qw/ssid count Yes/],
      [qw/ssid count No/],
    ];
  };
}

subtest 'portssid__one_ssid__labels_a_device_with_no_name_by_address' => sub {
  is_deeply csv_lines('portssid', { ssid => 'CORP' }, {}, \%NO_NAMES), [
    [qw/Device Port Name Broadcast Model SSID Vendor/],
    [qw/device.dns port.port device.name Yes device.model ssid device.vendor/],
    [ qw/ip port.port/, '', qw/Yes device.model ssid device.vendor/ ],
  ];
};

done_testing;
