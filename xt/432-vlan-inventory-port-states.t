#!/usr/bin/env perl

# VLAN Inventory counted the ports in a VLAN but not how many of them are in
# use, which is what someone tidying up a VLAN asks (#1019). Ports Up, Ports
# Down and Ports Shutdown split the Port Count, and that count and the Device
# Count stay as they were, also for a port VLAN whose port is not stored.
#
# CI has no database, so it checks the CSV against what the query selects, as
# in xt/277. With a database the counts are checked on rows in temporary tables
# which hide the real ones, in a transaction that is rolled back, so a site's
# own VLANs and ports are neither read nor changed.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use Text::CSV ();

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer qw/:syntax :tests/;
use Dancer::Plugin::DBIC ();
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
  no warnings qw/once redefine/;
  *App::Netdisco::Web::Plugin::Report::VlanInventory::schema = sub { $schema };
}

# the rows of the report's CSV, by VLAN and name
sub csv_lines {
  local $ENV{HTTP_X_REQUESTED_WITH};
  my $r = dancer_response(GET => '/ajax/content/report/vlaninventory');
  is $r->status, 200, 'answers';
  my $parser = Text::CSV->new({ binary => 1 });
  my ($head, @rows) = map { $parser->parse($_) or die $parser->error_diag; join ' ', $parser->fields }
    grep { length } split /\r?\n/, $r->content;
  return [ $head, sort @rows ];
}

my $HEADINGS = 'VLAN ID VLAN Name Device Count Port Count Ports Up Ports Down Ports Shutdown';

subtest 'vlaninventory__csv__has_every_column_the_query_selects' => sub {
  no warnings 'redefine';
  local *DBIx::Class::ResultSet::all = sub { return { map {($_ => $_)} @{ $_[0]->_resolved_attrs->{as} } } };
  is_deeply csv_lines(), [ $HEADINGS, 'vlan description dcount pcount ports_up ports_down ports_shutdown' ];
};

my $dbh = eval {
  my $real = Dancer::Plugin::DBIC::schema('netdisco');
  my $handle = $real->storage->dbh_do(sub { $_[1]->do('SELECT 1'); $_[1] });
  $schema = $real;
  $handle;
};
my $why = $@;

SKIP: {
  skip "no usable netdisco database: $why", 1 if not $dbh;

  local $dbh->{RaiseError} = 1;
  $dbh->begin_work;
  $dbh->do("CREATE TEMP TABLE $_ (LIKE $_ INCLUDING DEFAULTS) ON COMMIT DROP")
    for qw/device_vlan device_port_vlan device_port/;

  my $vlan = sub {
    $dbh->do('INSERT INTO device_vlan (ip, vlan, description) VALUES (?, ?, ?)', undef, @_);
  };
  # a port in a VLAN; with no state it is not in device_port
  my $port = sub {
    my ($ip, $port, $vlans, @state) = @_;
    $dbh->do('INSERT INTO device_port (ip, port, up_admin, up) VALUES (?, ?, ?, ?)',
      undef, $ip, $port, @state) if scalar @state;
    $dbh->do('INSERT INTO device_port_vlan (ip, port, vlan) VALUES (?, ?, ?)', undef, $ip, $port, $_)
      for @$vlans;
  };

  subtest 'vlaninventory__ports_in_each_state__are_counted_by_vlan_and_name' => sub {
    $vlan->('192.0.2.1', 10, 'Users');
    $vlan->('192.0.2.2', 10, 'Users');
    $vlan->('192.0.2.1', 20, 'Voice');
    $vlan->('192.0.2.2', 20, 'Phones');
    $vlan->('192.0.2.1', 30, 'Empty');

    $port->('192.0.2.1', 'Gi1', [10, 20], 'up', 'up');
    $port->('192.0.2.1', 'Gi2', [10], 'up', 'dormant');
    $port->('192.0.2.1', 'Gi3', [10], 'up', 'down');
    $port->('192.0.2.1', 'Gi4', [10], 'up', 'lowerLayerDown');
    $port->('192.0.2.1', 'Gi5', [10], 'up', undef);
    $port->('192.0.2.2', 'Gi1', [10, 20], 'down', 'down');
    $port->('192.0.2.2', 'Gi2', [10], 'down', 'up');
    $port->('192.0.2.2', 'Gi3', [10], undef, undef);

    # two switches with the same port names
    foreach my $ip ('192.0.2.3', '192.0.2.4') {
      $vlan->($ip, 40, 'Cameras');
      $port->($ip, 'Gi1', [40], 'up', 'up');
      $port->($ip, 'Gi2', [40], 'up', 'down');
      $port->($ip, 'Gi3', [40], 'testing', 'up');
    }

    is_deeply csv_lines(), [ $HEADINGS,
      '10 Users 2 8 2 3 3',
      '20 Phones 1 1 0 0 1',
      '20 Voice 1 1 1 0 0',
      '40 Cameras 2 6 2 2 2',
    ], 'and a VLAN with no ports is still not listed';
  };

  subtest 'vlaninventory__port_not_stored__is_only_in_the_port_count' => sub {
    $port->('192.0.2.1', 'Gi9', [20]);
    is scalar(grep { $_ eq '20 Voice 1 2 1 0 0' } @{ csv_lines() }), 1;
  };

  $dbh->rollback;
}

done_testing;
