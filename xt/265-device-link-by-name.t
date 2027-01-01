#!/usr/bin/env perl

# /device?q=NAME answered "no such device" when NAME was the device's own name
# (its SNMP sysName, device.name): the route matched only an IP address or a
# DNS name. Links in runbooks and chat use the name people know the switch by.
#
# Claims, kept apart:
#   - a link by name is sent on to the same page by IP address, as Search does,
#     so the tabs and the links on the page, which look q up by rules of their
#     own (search_for_device takes % and _ as wildcards), all get one device;
#   - an IP address or a DNS name, written as it is stored, still opens its
#     device, whatever other device has that text as its name;
#   - a DNS name in another case is sent on to its device too, unless another
#     device has that text as its name: then neither is picked;
#   - a name several devices share opens Device search, not one of them;
#   - the case of a name does not matter, and % _ and \ are plain text.
#
# The route runs for real, against a device table in an in-memory SQLite
# database, so the conditions it builds are run by a real SQL engine without a
# Netdisco database. When a Netdisco database is reachable the same cases also
# run against it, rolled back. The login is faked as in xt/178.
#
# No DANCER_ENVDIR=/dev/null here: that empties the DSN, and the PostgreSQL
# pass needs a real one.

use strict;
use warnings;
no warnings 'once'; # the glob overrides below are single-use by design

use Test::More 0.88;
use URI;
use URI::Escape 'uri_escape';
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::DB;
use Dancer ':tests';
use Dancer::Test;
use Dancer::Plugin::DBIC ();

plan skip_all => 'DBD::SQLite is not installed'
  unless eval { require DBD::SQLite; 1 };

config->{logger} = 'null';

# neither database here is deployed by netdisco-db-deploy
$SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /currently unversioned/ };

my ($db, $opened);

{
  no warnings 'redefine';
  *Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return { username => 'someone' } };
  *Dancer::Plugin::Auth::Extensible::user_roles     = sub { return wantarray ? ('admin') : ['admin'] };
  *App::Netdisco::Web::Device::schema = sub { return $db };
  *App::Netdisco::Util::Web::schema   = sub { return $db };
}

set trust_x_remote_user => 1;
# X-REMOTE_USER counts only from a trusted proxy, and Dancer::Test has no peer
$ENV{REMOTE_ADDR} = '127.0.0.1';

# only what is on the page matters here, not what each tab asks the database
setting('_device_tabs' => [
  map {{ tag => $_, label => $_, render_if => sub { 1 } }} qw/details ports/ ]);

hook 'before_template' => sub {
  my $device = shift->{netdisco_device} or return;
  $opened = $device->ip;
};

# The device page a link opens, as 'page IP', or where it is redirected, as
# [path, {query}]. Dancer::Test does not reset the cookie jar; see xt/178.
sub follow {
  my ($link) = @_;
  undef $opened;
  Dancer::Cookies->init;
  my $res = dancer_response(GET => $link, {
    headers => [ 'X-REMOTE_USER' => 'someone' ] });
  if ($res->status =~ /^30\d$/) {
    my $to = URI->new($res->header('Location'));
    return [ $to->path, { $to->query_form } ];
  }
  return $res->status == 200 ? "page $opened" : 'status '. $res->status;
}

sub link_to { return '/device?q='. uri_escape($_[0]) }

sub no_such_device { return ['/', { nosuchdevice => 1, device => $_[0] }] }

my @devices = (
  # ip             dns                      name
  ['192.0.2.1',    'xt265-a.example.com',   'XT265-Access-1'],
  ['192.0.2.2',    undef,                   'xt265-no-dns'],
  # named as another device's address, and as another's DNS name
  ['192.0.2.3',    'xt265-c.example.com',   '192.0.2.1'],
  ['192.0.2.4',    'xt265-d.example.com',   'xt265-a.example.com'],
  # named as an address no device has
  ['192.0.2.5',    'xt265-e.example.com',   '198.51.100.9'],
  ['192.0.2.6',    'xt265-f.example.com',   'xt265-twin'],
  ['192.0.2.7',    'xt265-g.example.com',   'XT265-Twin'],
  # each pair differs only where the first has a LIKE wildcard or escape
  ['192.0.2.8',    'xt265-h.example.com',   'xt265_rack_1'],
  ['192.0.2.9',    'xt265-i.example.com',   'xt265-rack-1'],
  ['192.0.2.10',   'xt265-j.example.com',   'xt265%core'],
  ['192.0.2.11',   'xt265-k.example.com',   'xt265-big-core'],
  ['192.0.2.12',   'xt265-l.example.com',   'xt265\\edge'],
  ['192.0.2.13',   'xt265-m.example.com',   'xt265edge'],
  ['192.0.2.14',   'xt265-n.example.com',   ''],
  ['192.0.2.15',   'xt265-o.example.com',   undef],
  ['2001:db8::16', 'xt265-p.example.com',   'xt265-v6'],
  ['192.0.2.17',   'xt265-q.example.com',   "xt265-caf\x{e9}"],
  # a Pseudo Device can be stored with a mask, and named the same
  ['192.0.2.20/24', undef,                  '192.0.2.20/24'],
);

sub cases {
  $db->resultset('Device')->create({ ip => $_->[0], dns => $_->[1], name => $_->[2] })
    for @devices;

  is_deeply follow('/device?tab=ports&q=XT265-Access-1&f=Gi1%2F0%2F1&c_mac=on'),
    ['/device', { tab => 'ports', q => '192.0.2.1', f => 'Gi1/0/1', c_mac => 'on' }],
    'link_by_name__one_device__goes_to_its_address_with_the_rest_of_the_link';
  is follow('/device?tab=ports&q=192.0.2.1&f=Gi1%2F0%2F1&c_mac=on'), 'page 192.0.2.1',
    'link_by_name__followed__opens_the_page';
  is_deeply follow(link_to('xt265-no-dns')), ['/device', { q => '192.0.2.2' }],
    'link_by_name__device_without_dns__goes_to_its_address';
  is_deeply follow(link_to('xt265-v6')), ['/device', { q => '2001:db8::16' }],
    'link_by_name__ipv6_device__goes_to_its_address';
  is_deeply follow(link_to('xt265-access-1')), ['/device', { q => '192.0.2.1' }],
    'link_by_name__other_case__goes_to_its_address';
  is_deeply follow('/device?q=xt265-caf%C3%A9'), ['/device', { q => '192.0.2.17' }],
    'link_by_name__not_ascii__goes_to_its_address';
  is_deeply follow('/t/netdisco/device?tab=ports&q=XT265-Access-1'),
    ['/t/netdisco/device', { tab => 'ports', q => '192.0.2.1' }],
    'link_by_name__tenant_url__stays_in_the_tenant';

  is follow(link_to('192.0.2.1')), 'page 192.0.2.1',
    'link_by_address__also_the_name_of_another_device__opens_the_address';
  is follow(link_to('xt265-a.example.com')), 'page 192.0.2.1',
    'link_by_dns__also_the_name_of_another_device__opens_the_dns_name';
  is_deeply follow(link_to('XT265-C.example.com')), ['/device', { q => '192.0.2.3' }],
    'link_by_dns__other_case__goes_to_its_address';
  is_deeply follow(link_to('XT265-A.example.com')),
    ['/search', { tab => 'device', q => 'XT265-A.example.com' }],
    'link_by_dns__other_case_and_the_name_of_another_device__opens_device_search';
  is_deeply follow(link_to('198.51.100.9')), ['/device', { q => '192.0.2.5' }],
    'link_by_name__looks_like_an_address_no_device_has__goes_to_the_named_device';
  # with the mask left on, this link would be redirected to itself for ever
  is_deeply follow(link_to('192.0.2.20/24')), ['/device', { q => '192.0.2.20' }],
    'link_by_name__address_stored_with_a_mask__goes_to_it_without_the_mask';

  is_deeply follow('/device?tab=ports&q=xt265-twin'),
    ['/search', { tab => 'device', q => 'xt265-twin' }],
    'link_by_name__two_devices__opens_device_search';
  is_deeply follow('/t/netdisco/device?q=xt265-twin'),
    ['/t/netdisco/search', { tab => 'device', q => 'xt265-twin' }],
    'link_by_name__two_devices_in_a_tenant__stays_in_the_tenant';

  is_deeply follow(link_to('xt265_rack_1')), ['/device', { q => '192.0.2.8' }],
    'link_by_name__underscore__is_not_a_wildcard';
  is_deeply follow(link_to('xt265%core')), ['/device', { q => '192.0.2.10' }],
    'link_by_name__percent__is_not_a_wildcard';
  is_deeply follow(link_to('xt265\\edge')), ['/device', { q => '192.0.2.12' }],
    'link_by_name__backslash__is_not_an_escape';
  foreach my $q ('xt265%', 'xt265-access-_', 'xt265-access', 'xt265-nowhere') {
    is_deeply follow(link_to($q)), no_such_device($q),
      "link_by_name__no_device_has_exactly_$q\__is_no_such_device";
  }
  is_deeply follow('/device?q='), no_such_device(''),
    'link_without_a_name__device_with_an_empty_name__is_no_such_device';
}

# an in-memory database with the columns the Device class has, and the one
# PostgreSQL function the route calls
{
  $db = App::Netdisco::DB->connect('dbi:SQLite:dbname=:memory:', '', '',
    { sqlite_unicode => 1 });
  my $dbh = $db->storage->dbh;
  $dbh->sqlite_create_function('host', 1, sub { $_[0] =~ s{/.*}{}r });
  $dbh->do('CREATE TABLE device ('
    . (join ', ', map {"$_ text"} $db->source('Device')->columns) .')');
  note 'SQLite ', $dbh->{sqlite_version};
  subtest 'sqlite' => sub { cases() };
}

# PostgreSQL, when a Netdisco database is reachable
SKIP: {
  my $pg = eval {
    my $s = Dancer::Plugin::DBIC::schema('netdisco');
    $s->storage->dbh_do(sub { $_[1]->do('SELECT 1 FROM device LIMIT 1') });
    $s;
  };
  (my $why = $@ || '') =~ s/\n.*//s;
  skip "no usable netdisco database, PostgreSQL pass not run: $why", 1 if not $pg;

  $db = $pg;
  note 'PostgreSQL ', $db->storage->dbh->{pg_server_version};
  $db->txn_begin;
  subtest 'postgresql' => sub { cases() };
  $db->txn_rollback;
}

done_testing;
