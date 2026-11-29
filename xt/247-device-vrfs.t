#!/usr/bin/env perl

use strict;
use warnings;

# A device's VRFs, on three surfaces: the VRFs tab (hidden unless the device
# has a named VRF), its API endpoint, and the Addresses tab's VRF link.
# The tab reuses the L3 Domains report's columns and filters them to one
# device, so the select must not drift from the report's.
# The default table is stored as vrf = '' and shown as "default", with a blank
# unlinked Domain cell, because it belongs to no domain. CI has no database:
# the helpers are called directly, the tab's render_if gets a stub device, and
# the templates are rendered with fixed rows.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use Dancer ':syntax';
use App::Netdisco::Web::Plugin::Report::L3Domains;
use App::Netdisco::Web::Plugin::Device::Vrfs;
use App::Netdisco::Util::L3Domain qw/mark_named_vrf label_rows_by_domain device_vrf_search attach_vrf_domains
  attach_domain_labels/;
use YAML::XS ();
use lib 'xt/lib';
use Test::Netdisco::Snapshot qw/render_template/;

sub vrfs_html {
  return render_template('ajax/device/vrfs.tt', { uri_for => sub { $_[0] }, @_ });
}

sub json_block {
  my ($json) = shift =~ m{<script type="application/json" id="nd-results-device-vrfs">(.*?)</script>}s;
  return $json;
}

my @rows = (
  { vrf => 'default', kind => undef, domain_id => undef, domain => undef, named_vrf => 0,
    rd => undef, rt_import => [], rt_export => [], l3_isid => undef },
  { vrf => 'RED', kind => 'vrf', domain_id => 3, domain => 'RED (I-SID 30001)', named_vrf => 1,
    rd => '65000:1', rt_import => ['65000:1', '65000:2'], rt_export => ['65000:1'], l3_isid => 30001 },
);

subtest 'device_vrf_search__ip__filters_by_device_and_keeps_report_columns' => sub {
  my ($where, $attrs) = device_vrf_search('192.0.2.1');
  is_deeply $where, { 'me.ip' => '192.0.2.1' }, 'one device, default table included';
  my (undef, $report) = App::Netdisco::Web::Plugin::Report::L3Domains::vrf_search([], 0);
  is_deeply $attrs->{as}, $report->{as}, 'the report columns';
  is_deeply $attrs->{select}, $report->{select}, 'from the same select';
  is_deeply $attrs->{order_by}, ['me.vrf'], 'default table first';
};

subtest 'mark_named_vrf__default_row__unflagged_and_domain_cleared' => sub {
  my $input = [
    { vrf => '', domain_id => undef, domain => 'not grouped' },
    { vrf => 'RED', domain_id => 3, domain => 'RED (I-SID 30001)' },
  ];
  my $marked = mark_named_vrf($input);
  is $marked->[0]{named_vrf}, 0, 'default table unflagged';
  is $marked->[0]{domain}, undef, 'its domain label cleared';
  is $marked->[0]{domain_id}, undef, 'and its id';
  is $marked->[0]{vrf}, '', 'vrf not relabeled';
  is $marked->[1]{named_vrf}, 1, 'named VRF flagged';
  is $marked->[1]{domain}, 'RED (I-SID 30001)', 'domain kept';
  is $marked->[1]{domain_id}, 3, 'id kept';
  is $input->[0]{domain}, 'not grouped', 'the input is not modified';
  ok !exists $input->[1]{named_vrf}, 'not even a named row';
};

{
  package Fake::Vrfs;
  sub search { my ($self, $cond) = @_; $$self{cond} = $cond; $$self{searches}++; return $self }
  sub count { return $_[0]{count} }
  package Fake::Device;
  sub new { my ($class, $count, $ip) = @_; return bless { ip => $ip, vrfs => bless({ count => $count }, 'Fake::Vrfs') }, $class }
  sub ip { return $_[0]{ip} }
  sub vrfs { return $_[0]{vrfs} }
}

my $tab = (grep { $_->{tag} eq 'vrfs' } @{ setting('_device_tabs') })[0];

subtest 'render_if__no_device__true' => sub {
  ok $tab->{render_if}->(undef), 'a caller with no device keeps the tab';
  ok $tab->{render_if}->(), 'and with no argument at all';
};

subtest 'render_if__device_with_only_default__false' => sub {
  my $device = Fake::Device->new(0, '192.0.2.10');
  ok !$tab->{render_if}->($device), 'hidden';
  is_deeply $device->vrfs->{cond}, { vrf => { '!=' => '' } }, 'by asking for a named VRF';
};

subtest 'render_if__device_with_named_vrf__true' => sub {
  my $device = Fake::Device->new(1, '192.0.2.11');
  ok $tab->{render_if}->($device), 'shown';
  is_deeply $device->vrfs->{cond}, { vrf => { '!=' => '' } }, 'by asking for a named VRF';
};

subtest 'render_if__repeated_calls__one_query_per_device' => sub {
  my $device = Fake::Device->new(1, '192.0.2.12');
  ok $tab->{render_if}->($device) for 1 .. 4;
  is $device->vrfs->{searches}, 1, 'four calls, one query';
  my $other = Fake::Device->new(0, '192.0.2.13');
  ok !$tab->{render_if}->($other), 'another device is asked separately';
  is $other->vrfs->{searches}, 1, 'with its own query';
};

subtest 'tab__registered_after_vlans' => sub {
  my @plugins = @{ YAML::XS::LoadFile('share/config.yml')->{web_plugins} };
  my ($vlans) = grep { $plugins[$_] eq 'Device::Vlans' } 0 .. $#plugins;
  is $plugins[$vlans + 1], 'Device::Vrfs', 'enabled right after Device::Vlans';
  ok $tab, 'registered under its tag';
  is $tab->{label}, 'VRFs', 'label';
  ok $tab->{provides_csv}, 'provides CSV';
};

subtest 'template__rows__json_block_and_renderers' => sub {
  my ($html, $error) = vrfs_html(results => to_json(\@rows), has_isid => 0);
  is $error, undef, 'renders';
  is_deeply from_json(json_block($html)), \@rows, 'rows travel as JSON';
  my ($table) = $html =~ m{data-nd-table='(.*?)'}s;
  my @cols = @{ from_json($table)->{columns} };
  is_deeply [ map { $_->{data} } @cols ], [qw/vrf kind domain rd rt_import rt_export/], 'column order, no I-SID';
  my %render = map { $_->{data} => $_->{render} } @cols;
  is_deeply $render{domain}, { name => 'reportLink', report => 'report_l3domains', param => 'domain',
    key => 'domain_id', show => 'domain', onlyIf => 'named_vrf' }, 'domain link only for a named VRF';
  is_deeply $render{rt_import}, { name => 'join', key => 'rt_import', with => ', ' }, 'import RTs joined';
  is_deeply $render{rt_export}, { name => 'join', key => 'rt_export', with => ', ' }, 'export RTs joined';
  is $render{$_}, 'escape', "$_ is text" for qw/vrf kind rd/;
  like $html, qr{"report_l3domains":\s*"/report/l3domains"}, 'report url';
  my @headers = $html =~ m{<th>(.*?)</th>}g;
  is_deeply \@headers, ['VRF', 'Kind', 'L3 Domain (grouping)', 'RD', 'Import RTs', 'Export RTs'], 'headers';
  unlike $html, qr{<tbody>}, 'no server-rendered rows';
};

subtest 'template__table__own_id_not_the_vlans_one' => sub {
  my ($html) = vrfs_html(results => to_json(\@rows), has_isid => 0);
  like $html, qr{<table id="dvrf-data-table"}, 'own table id';
  unlike $html, qr{id="data-table"}, 'not the shared one';
};

subtest 'template__has_isid__adds_isid_column_and_header' => sub {
  my ($html, $error) = vrfs_html(results => to_json(\@rows), has_isid => 1);
  is $error, undef, 'renders';
  my ($table) = $html =~ m{data-nd-table='(.*?)'}s;
  my @cols = @{ from_json($table)->{columns} };
  is $cols[-1]{data}, 'l3_isid', 'last column is the I-SID';
  is $cols[-1]{render}, 'escape', 'as text';
  my @headers = $html =~ m{<th>(.*?)</th>}g;
  is $headers[-1], 'I-SID', 'with its header';
  is scalar @headers, scalar @cols, 'one header per column';
};

subtest 'template__names_with_markup__cannot_close_the_json_block' => sub {
  my $hostile = '</script><b>R&D</b>';
  my ($html) = vrfs_html(has_isid => 0,
    results => to_json([ { %{ $rows[1] }, vrf => $hostile, rd => $hostile, rt_import => [$hostile] } ]));
  unlike $html, qr{</script><b>}, 'no raw markup from device data';
  is from_json(json_block($html))->[0]{vrf}, $hostile, 'carried intact';
};

subtest 'csv__rows__every_column_with_default_label' => sub {
  my ($csv, $error) = render_template('ajax/device/vrfs_csv.tt', { results => \@rows });
  is $error, undef, 'renders';
  like $csv, qr/^VRF,Kind,Domain,RD,"Import RTs","Export RTs",I-SID$/m, 'header';
  like $csv, qr/^default,,,,,,$/m, 'default table: label, blank domain';
  like $csv, qr/^RED,vrf,"RED \(I-SID 30001\)",65000:1,"65000:1, 65000:2",65000:1,30001$/m, 'named row';
};

# the route labels before marking, so the default table stays blank instead of
# reading "not grouped"
subtest 'route_rows__labels_then_mark__default_blank_named_labeled_markup_escaped' => sub {
  my $hostile = '<b>x</b>';
  my $labels = { 3 => "$hostile (same name)" };
  my $shaped = label_rows_by_domain( mark_named_vrf( attach_domain_labels(
    [ { vrf => '', domain_id => undef }, { vrf => 'RED', domain_id => 3 }, { vrf => 'BLUE', domain_id => undef } ],
    $labels ) ), 1 );
  is $shaped->[0]{domain}, undef, 'default row blank';
  is $shaped->[0]{domain_id}, undef, 'and unlinked';
  is $shaped->[1]{domain}, "$hostile (same name)", 'named row carries its label';
  is $shaped->[2]{domain}, 'not grouped', 'a named VRF in no domain';
  my ($html, $error) = vrfs_html(results => to_json($shaped), has_isid => 0);
  is $error, undef, 'renders';
  like $html, qr/\\u003cb>x|\x{5c}u003cb>x/, 'markup in a label is escaped in the JSON block';
  unlike $html, qr{<b>x</b>}, 'no raw markup';
};

subtest 'route_rows__marked_and_labeled__match_template_input' => sub {
  my $shaped = label_rows_by_domain( mark_named_vrf([ { vrf => '', domain => 'not grouped', domain_id => undef } ]), 1 );
  is $shaped->[0]{vrf}, 'default', 'default table labeled';
  is $shaped->[0]{named_vrf}, 0, 'unflagged';
  is $shaped->[0]{domain}, undef, 'no domain';
};

# a site may leave Report::L3Domains out of web_plugins; loading the tab must
# not register that report's routes
subtest 'tab_plugin__loaded_alone__does_not_load_the_report_plugin' => sub {
  my $code = q{BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' } use App::Netdisco; }
    . q{require App::Netdisco::Web::Plugin::Device::Vrfs; }
    . q{exit( exists $INC{'App/Netdisco/Web/Plugin/Report/L3Domains.pm'} ? 1 : 0 );};
  is system($^X, '-Ilib', '-e', $code), 0, 'report plugin not in %INC';
};

subtest 'api__vrfs__swagger_path_documented' => sub {
  require App::Netdisco::Web::API::Objects;
  my $path = Dancer::Plugin::Swagger->instance->doc->{paths}{'/api/v1/object/device/{ip}/vrfs'};
  ok $path && $path->{get}, 'GET /object/device/{ip}/vrfs is documented';
};

subtest 'device_vrf_to_json__default_row__raw_vrf_and_domain_zero' => sub {
  require App::Netdisco::DB;
  my $schema = App::Netdisco::DB->clone;
  my $row = $schema->resultset('DeviceVrf')->new_result({ ip => '192.0.2.1', vrf => '' });
  my $json = $row->TO_JSON;
  is $json->{vrf}, '', 'the raw empty vrf is kept';
  is_deeply $json->{l3_domain}, { id => 0, name => '' }, 'default table is domain 0';
};

subtest 'attach_vrf_domains__named_grouped_ungrouped_default__domain_id_by_raw_vrf' => sub {
  my $given = [ { vrf => 'RED' }, { vrf => 'BLUE' }, { vrf => '' } ];
  my $copies = attach_vrf_domains($given, { RED => 3 });
  is_deeply [ map { $_->{domain_id} } @$copies ], [3, undef, undef], 'domain per VRF';
  ok !exists $given->[0]{domain_id}, 'input rows untouched';
};

subtest 'addresses__pipeline__default_plain_ungrouped_links_blank' => sub {
  my $rows = label_rows_by_domain(
    mark_named_vrf( attach_vrf_domains([ { vrf => '' }, { vrf => 'BLUE' } ], { RED => 3 }) ), 1 );
  is $rows->[0]{vrf}, 'default', 'default labeled';
  is $rows->[0]{named_vrf}, 0, 'default is not linked';
  is $rows->[1]{named_vrf}, 1, 'named VRF is linked';
  is $rows->[1]{domain_id}, undef, 'ungrouped VRF has no domain id, so the link asks for blank';
};

sub addresses_html {
  my $multi = shift;
  return render_template('ajax/device/addresses.tt', { uri_for => sub { $_[0] }, results => '[]',
    multi_domain => $multi, user_has_role => sub { 0 } });
}

subtest 'addresses_template__multi_domain__vrf_column_is_report_link' => sub {
  my ($html, $error) = addresses_html(1);
  is $error, undef, 'renders';
  my ($table) = $html =~ m{data-nd-table='(.*?)'}s;
  my ($vrf) = grep { $_->{data} eq 'vrf' } @{ from_json($table)->{columns} };
  is_deeply $vrf->{render}, { name => 'reportLink', report => 'report_l3domains', param => 'domain',
    key => 'domain_id', show => 'vrf', onlyIf => 'named_vrf' }, 'VRF links to its domain';
  like $html, qr{"report_l3domains":\s*"/report/l3domains"}, 'report url';
};

subtest 'addresses_template__single_domain__no_vrf_column' => sub {
  my ($html, $error) = addresses_html(0);
  is $error, undef, 'renders';
  my ($table) = $html =~ m{data-nd-table='(.*?)'}s;
  is scalar(grep { $_->{data} eq 'vrf' } @{ from_json($table)->{columns} }), 0, 'no vrf column';
};

done_testing;
