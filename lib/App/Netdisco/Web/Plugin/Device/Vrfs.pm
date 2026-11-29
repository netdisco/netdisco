package App::Netdisco::Web::Plugin::Device::Vrfs;

use strict;
use warnings;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::L3Domain qw/label_rows_by_domain mark_named_vrf device_vrf_search/;

# the default table alone is not worth a tab, and an undef device (a template
# copied before render_if existed) must keep the tab visible
register_device_tab({
  tag => 'vrfs', label => 'VRFs', provides_csv => 1,
  render_if => sub {
    my $device = shift or return 1;
    return $device->vrfs->search({ vrf => { '!=' => '' } })->count ? 1 : 0;
  },
});

get '/ajax/content/device/vrfs' => require_login sub {
    my $q = param('q');

    my $device = schema(vars->{'tenant'})->resultset('Device')
      ->search_for_device($q) or send_error('Bad device', 400);
    my @found = schema(vars->{'tenant'})->resultset('DeviceVrf')->search(
      device_vrf_search( $device->ip )
    )->hri->all;

    return unless scalar @found;

    my $results = label_rows_by_domain( mark_named_vrf( \@found ), 1 );

    if (request->is_ajax) {
      template 'ajax/device/vrfs.tt', {
        results => to_json($results),
        has_isid => scalar( grep { defined $_->{l3_isid} } @$results ),
      }, { layout => 'noop' };
    }
    else {
      header( 'Content-Type' => 'text/comma-separated-values' );
      template 'ajax/device/vrfs_csv.tt', { results => $results },
        { layout => 'noop' };
    }
};

true;
