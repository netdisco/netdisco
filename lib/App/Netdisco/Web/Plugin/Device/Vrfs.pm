package App::Netdisco::Web::Plugin::Device::Vrfs;

use strict;
use warnings;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::L3Domain qw/label_rows_by_domain mark_named_vrf device_vrf_search
  l3_domain_labels attach_domain_labels/;

# render_if is called with the device row; it must return true for undef
# because a site-local device.tt copied before render_if received the device
# calls it with no argument. The device page asks up to four times, so the
# answer is kept for the request.
register_device_tab({
  tag => 'vrfs', label => 'VRFs', provides_csv => 1,
  render_if => sub {
    my $device = shift or return 1;
    my $cache = var('vrfs_tab_shown') || var('vrfs_tab_shown' => {});
    my $key = $device->ip;
    return $cache->{$key} //= $device->vrfs->search({ vrf => { '!=' => '' } })->count ? 1 : 0;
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

    # labels first: mark_named_vrf blanks the default table's domain, which
    # would otherwise read "not grouped"
    my %ids = map { $_->{domain_id} => 1 } grep { defined $_->{domain_id} } @found;
    my $labeled = attach_domain_labels( \@found,
      l3_domain_labels( schema(vars->{'tenant'}), [ sort { $a <=> $b } keys %ids ] ) );
    my $results = label_rows_by_domain( mark_named_vrf($labeled), 1 );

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
