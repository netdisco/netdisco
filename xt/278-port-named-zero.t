#!/usr/bin/env perl

# A port can be called 0, and "0" is false in Perl. A link to that port showed
# every port of the device, its port log and the list of nodes behind its
# "N nodes" were refused as a bad request, a change made to it was left out of
# the log, and expiring its nodes expired those of the whole device. An empty
# filter still means every port.
#
# CI has no database, so the routes run against a schema that cannot connect,
# and what is checked is the query each one would have sent.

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
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Worker::Plugin::ExpireNodes;
use Dancer qw/:syntax :tests/;
use Dancer::Test;

# a request empties the vars
my ($expire) = @{ vars->{'workers'}{'expirenodes'}{'main'}{'_base_'}{0} };

setting('no_auth' => 1);
config->{logger} = 'null';

my $schema = do {
  local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
  my $s = App::Netdisco::DB->clone;
  $s->storage_type('::DBI::Pg');
  $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
  $s;
};

sub stored { my $row = $schema->resultset(shift)->new_result(shift); $row->in_storage(1); $row }

my ($asked, $found, @logged, @queued);
{
  no warnings qw/once redefine/;
  *App::Netdisco::Web::Plugin::Device::Ports::schema   = sub { $schema };
  *App::Netdisco::Web::Plugin::Report::PortLog::schema = sub { $schema };
  *App::Netdisco::Web::Plugin::Device::Ports::_stitch_nodes = sub { };
  *App::Netdisco::DB::ResultSet::DevicePort::_assert_port_sortkey = sub { };

  *App::Netdisco::DB::ResultSet::Device::search_for_device = sub { stored(Device => { ip => '192.0.2.1' }) };
  *DBIx::Class::ResultSet::count = sub { 1 };
  *DBIx::Class::ResultSet::find  = sub { $found = $_[1]; stored(DevicePort => { ip => '192.0.2.1', %$found }) };

  # what the last query on the table asked of the columns a port is found by
  *DBIx::Class::ResultSet::all = sub {
    my $rs = shift;
    return unless $rs->result_source->source_name =~ m/^DevicePort(?:Log)?$/;
    my (undef, @bind) = @{ ${ $rs->as_query } };
    $asked = { map { $_->[0]->{dbic_colname} => $_->[1] }
      grep { ($_->[0]->{dbic_colname} || '') =~ m/^(?:me\.)?(?:port|descr|slave_of|name)$/ } @bind };
    return;
  };
  *DBIx::Class::ResultSet::next = \&DBIx::Class::ResultSet::all;

  *App::Netdisco::Web::PortControl::schema = sub { $schema };
  *App::Netdisco::Web::PortControl::jq_insert = sub { push @queued, $_[0]->{log} };
  *App::Netdisco::Web::PortControl::user_has_role = sub { 1 };
  *Dancer::Plugin::Auth::Extensible::logged_in_user = sub { { username => 'admin' } };
  *Dancer::Plugin::Auth::Extensible::user_roles = sub { 'admin' };
  *App::Netdisco::DB::txn_do = sub { $_[1]->() };
  *DBIx::Class::ResultSet::create = sub { push @logged, $_[1]->{port} };
}

sub ask {
  my ($path, $params, $csv) = @_;
  ($asked, $found) = ();
  local $ENV{HTTP_X_REQUESTED_WITH} = ($csv ? undef : 'XMLHttpRequest');
  return dancer_response(GET => "/ajax/content/$path", { params => { q => '192.0.2.1', %$params } })->status;
}

sub ports_asked {
  ask('device/ports', { port_state => [qw/up down shut/], %{ $_[0] } }, $_[1]);
  return $asked;
}

foreach my $csv (0, 1) {
  my $output = ($csv ? 'csv' : 'page');

  subtest "ports__filter_of_zero__${output}_finds_the_port_called_0" => sub {
    is_deeply ports_asked({ f => '0', prefer => 'port' }, $csv),
      { 'me.port' => '0', 'me.descr' => '0', 'me.slave_of' => '0' }, 'as a port';
    is_deeply ports_asked({ f => '0', prefer => 'name' }, $csv),
      { 'me.name' => '0' }, 'as a name';
    is_deeply ports_asked({ f => '0', prefer => 'port', partial => 'on' }, $csv),
      { 'me.port' => '%0%', 'me.descr' => '%0%', 'me.slave_of' => '%0%' }, 'as part of a port';
  };

  subtest "ports__empty_filter__${output}_still_has_every_port" => sub {
    is_deeply ports_asked({ %$_ }, $csv), {}, join ' ', 'params:', %$_
      for {}, { f => '' }, { f => '', prefer => 'port' }, { f => '', prefer => 'name' };
  };
}

subtest 'ports__port_called_0__can_be_hidden' => sub {
  no warnings 'redefine';
  local *DBIx::Class::ResultSet::all = sub {
    return unless $_[0]->result_source->source_name eq 'DevicePort';
    return map { stored(DevicePort => { ip => '192.0.2.1', port => $_, up => 'up', up_admin => 'up' }) } 0, 1, 2;
  };
  local config->{'hide_deviceports'} = [{ any => ['port:[01]'] }];
  my $csv = dancer_response(GET => '/ajax/content/device/ports',
    { params => { q => '192.0.2.1', f => '', c_port => 'on', port_state => [qw/up down shut/] } })->content;
  is_deeply [ $csv =~ m/^"?(\d+)/mg ], [2], 'by hide_deviceports, as any other is';
};

subtest 'ports__lag_or_neighbor_port_called_0__is_shown' => sub {
  foreach my $known (1, 0) {
    my $vars = {
      params => { c_port => 1, c_neighbors => 1 }, settings => { domain_suffix => '' },
      results => [ { port => '1', slave_of => '0', remote_ip => '192.0.2.9', remote_port => '0',
        get_column => sub { $known && $_[0] eq 'neighbor_ip' ? '192.0.2.9' : undef } } ],
    };
    my ($html) = render_template('ajax/device/ports.tt', $vars);
    like $html, qr/title="LAG member/, 'the LAG icon';
    is scalar(() = $html =~ m/&f=0&prefer=port"/g), 1 + $known, 'a link to each port that is known';
    like $html, qr/>192\.0\.2\.9<\/a>\s+- 0\s/, 'the port of an undiscovered neighbor' if not $known;
    my ($csv) = render_template('ajax/device/ports_csv.tt', $vars);
    like $csv, qr/192\.0\.2\.9/, 'the neighbor in the CSV';
  }
};

# 0 is read as a VLAN, as any other number is, unless the link or form says port
subtest 'ports__number_with_no_preference__is_still_a_vlan' => sub {
  is_deeply ports_asked({ f => $_ }), {}, "number $_" for qw/0 24/;
};

subtest 'port_nodes__port_called_0__is_found' => sub {
  is ask('device/port/nodes', { port => '0' }), 200, 'answers';
  is_deeply $found, { port => '0' }, 'for that port';
  is ask('device/port/nodes', { port => '' }), 400, 'an empty port is still refused';
  is ask('device/port/nodes', {}), 400, 'and so is none';
};

subtest 'portlog__port_called_0__is_found' => sub {
  is ask('report/portlog', { f => '0' }), 200, 'answers';
  is_deeply $asked, { port => '0' }, 'for that port';
  is ask('report/portlog', { f => '' }), 400, 'an empty port is still refused';
  is ask('report/portlog', {}), 400, 'and so is none';
};

subtest 'port_suggestions__zero_typed__filters_the_ports' => sub {
  no warnings qw/once redefine/;
  local *App::Netdisco::Web::TypeAhead::schema = sub { $schema };
  local *DBIx::Class::ResultSet::find = sub { stored(Device => { ip => '192.0.2.1' }) };
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  foreach my $n (1, 2) {
    foreach my $case ([ '0', { port => '%0%' } ], [ '', {} ]) {
      $asked = undef;
      dancer_response(GET => '/ajax/data/port/typeahead',
        { params => { "dev$n" => '192.0.2.1', "port$n" => $case->[0] } });
      is_deeply $asked, $case->[1], "port$n '$case->[0]'";
    }
  }
};

subtest 'portcontrol__port_called_0__is_in_the_port_log' => sub {
  local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
  my $send = sub { (@logged, @queued) = (); dancer_response(POST => '/ajax/portcontrol',
    { params => { device => '192.0.2.1', action => 'down', @_ } })->status };

  is $send->(field => 'c_port', port => '0'), 200, 'answers';
  is_deeply \@logged, ['0'], 'logged for that port';
  like $queued[0], qr/p:\[0\]/, 'and named in the job';
  $send->(field => 'location', port => '');
  is_deeply \@logged, [], 'a change to the device is not';
};

subtest 'expirenodes__port_called_0__expires_only_its_nodes' => sub {
  my $deleted;
  no warnings qw/once redefine/;
  local *App::Netdisco::Worker::Plugin::ExpireNodes::schema = sub { $schema };
  local *App::Netdisco::DB::ResultSet::Node::delete = sub {
    my (undef, @bind) = @{ ${ $_[0]->as_query } };
    $deleted = { map { $_->[0]->{dbic_colname} => $_->[1] } @bind };
  };
  foreach my $case ([ '0', { port => '0' } ], [ undef, {} ]) {
    $expire->(App::Netdisco::Backend::Job->new({ job => 0, action => 'expirenodes',
      device => stored(Device => { ip => '192.0.2.1' }), port => $case->[0] }));
    is_deeply $deleted, { switch => '192.0.2.1', %{ $case->[1] } },
      (defined $case->[0] ? 'only those of the port' : 'with no port, those of the device');
  }
};

done_testing;
