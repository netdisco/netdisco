#!/usr/bin/env perl

# The Ports tab legend lists a Wireless Client icon, but every node was drawn
# with the laptop. The rows of node_wireless are only fetched for the SSID
# option, so the node query carries an is_wireless flag of its own, on every
# load. #1765.
#
# The last subtest needs a database; it runs inside a transaction that is
# rolled back.

use strict;
use warnings;

use Test::More 0.88;
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';

{
    package NetdiscoSchema;
    use App::Netdisco;
    use Dancer qw/:moose :script/;
    use Dancer::Plugin::DBIC 'schema';
    sub connected { my $s = schema('netdisco'); $s->storage->dbh_do(sub { $_[1]->do('SELECT 1') }); return $s }
}

# _stitch_nodes only needs the port name, and the template finds the rest as
# hash keys, as it does on the real row
{
    package Fake::PortRow;
    sub new { my ($class, %args) = @_; return bless { %args }, $class }
    sub port { return $_[0]->{port} }
}

require App::Netdisco::Web::Plugin::Device::Ports;
use App::Netdisco::DB;

my $switch = '192.0.2.1';
my @node_sources = qw/nodes active_nodes nodes_with_age active_nodes_with_age/;

my $offline = do {
    local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /unversioned/ };
    my $s = App::Netdisco::DB->clone;
    $s->storage_type('::DBI::Pg');
    $s->connection('dbi:Pg:dbname=netdisco_xt_offline;host=127.0.0.1;port=1');
    $s;
};

sub stitch {
    my ($schema, $nodes_name, $extra_prefetch, @ports) = @_;
    my @rows = map { Fake::PortRow->new(port => $_) } @ports;
    App::Netdisco::Web::Plugin::Device::Ports::_stitch_nodes(
      $schema, $switch, \@rows, $nodes_name, 'ips', ['me.mac', 'ips.ip'],
      $extra_prefetch);
    return @rows;
}

# the port row and the SQL, with the database's answer supplied
sub stitch_offline {
    my ($nodes_name, $extra_prefetch, @nodes) = @_;
    my $sql;
    no warnings 'redefine';
    local *DBIx::Class::ResultSet::all
      = sub { $sql = ${ $_[0]->as_query }->[0]; return @nodes };
    my ($row) = stitch($offline, $nodes_name, $extra_prefetch, 'Gi1/1');
    return ($row, $sql);
}

sub node_html {
    my (%node) = @_;
    my ($row) = stitch_offline('nodes', [], { port => 'Gi1/1', vlan => 0,
      mac => '02:00:00:00:00:01', active => 1, ips => [], %node });
    my ($html, $error) = render_template('ajax/device/port_nodes.tt', {
        row => $row, params => {}, mac_format_call => 'as_ieee',
        settings => { devport_ips_collapse_threshold => 10 },
    });
    is $error, undef, 'port_nodes renders';
    return $html // '';
}

subtest 'stitchNodes__every_node_source__selects_the_flag_without_the_ssid_option' => sub {
    foreach my $nodes_name (@node_sources) {
        my (undef, $sql) = stitch_offline($nodes_name, []);
        like $sql, qr/(?<!NOT )EXISTS \(SELECT 1 FROM node_wireless (\w+) WHERE \1\.mac = me\.mac\)/,
          "$nodes_name: flag matched on MAC";
        unlike $sql, qr/JOIN node_wireless/, "$nodes_name: and no wireless rows fetched";
    }
};

subtest 'portNodes__wireless_client__has_the_icon_and_name_in_the_legend' => sub {
    my ($legend) = render_template('sidebar/device/ports.tt');
    my ($icon) = $legend =~ m{<i class="fa-li fas (fa-[\w-]+)"></i>&nbsp; Wireless Client</li>};
    ok $icon, 'the legend lists a Wireless Client icon' or return;

    my $html = node_html(is_wireless => 1);
    like $html, qr{<i class="fas \Q$icon\E" title="Wireless Client"></i>}, 'icon and name';
    unlike $html, qr/fa-laptop/, 'in place of the laptop';
};

subtest 'portNodes__other_client__keeps_the_laptop' => sub {
    my $html = node_html(is_wireless => 0);
    like $html, qr{<i class="fas fa-laptop" title="Client"></i>}, 'laptop icon and name';
    unlike $html, qr/fa-signal/, 'no wireless icon';
};

subtest 'portNodes__archived_wireless_client__has_both_icons' => sub {
    my $html = node_html(is_wireless => 1, active => 0);
    like $html, qr/fa-book.*fa-signal/s, 'archived, then wireless';
};

my $schema = eval { NetdiscoSchema::connected() };
my $why = $@;

SKIP: {
    skip "no usable netdisco database: $why", 1 if not $schema;

    subtest 'stitchNodes__database__flags_nodes_with_a_node_wireless_row' => sub {
        my %mac = (wired => '02:00:00:00:00:01', wifi => '02:00:00:00:00:02',
                   archived_wifi => '02:00:00:00:00:03');
        my %name = reverse %mac;

        eval { $schema->txn_do(sub {
            foreach my $name (sort keys %mac) {
                my $active = ($name =~ m/^archived/ ? 0 : 1);
                $schema->resultset('Node')->create({ mac => $mac{$name},
                  switch => $switch, port => 'Gi1/1', vlan => '1', active => $active });
                $schema->resultset('NodeIp')->create({ mac => $mac{$name}, vrf => '',
                  ip => "198.51.100.$_". substr($mac{$name}, -1), active => $active }) for 1, 2;
                next if $name eq 'wired';
                $schema->resultset('NodeWireless')->create({ mac => $mac{$name}, ssid => $_ })
                  for qw/CORP GUEST/;
            }

            foreach my $nodes_name (@node_sources) {
                my %expected = (wired => 0, wifi => 1);
                $expected{archived_wifi} = 1 if $nodes_name !~ m/^active/;

                foreach my $extra ([], [qw/wireless netbios manufacturer/]) {
                    my ($row) = stitch($schema, $nodes_name, $extra, 'Gi1/1');
                    my @nodes = @{ $row->{stitched_nodes} };
                    my $label = "$nodes_name, prefetching ". (join(' ', @$extra) || 'nothing else');

                    is_deeply { map {; $name{ $_->{mac} } => ($_->{is_wireless} ? 1 : 0) } @nodes },
                      \%expected, "$label: only wireless clients are flagged";
                    is_deeply [ map { scalar @{ $_->{stitched_ips} } } @nodes ],
                      [ (2) x scalar keys %expected ], "$label: one entry a node, with its IPs";
                }
            }
            die "rollback\n";
        }) };
        like $@, qr/^(?:\{UNKNOWN\}: )?rollback/, 'ran and rolled back';
    };
}

done_testing;
