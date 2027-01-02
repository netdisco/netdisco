package App::Netdisco::Web::Plugin::Report::VlanInventory;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;

register_report(
    {   category     => 'VLAN',
        tag          => 'vlaninventory',
        label        => 'VLAN Inventory',
        provides_csv => 1,
        api_endpoint => 1,
    }
);

get '/ajax/content/report/vlaninventory' => require_login sub {
    my @results = schema(vars->{'tenant'})->resultset('DeviceVlan')->search(
        { 'me.description' => { '!=', 'NULL' },
          'me.vlan' => { '>' => 0 },
          'ports.vlan' => { '>' => 0 },
        },
        {   join   => { 'ports' => [qw/ vlan_entry port /] },
            select => [
                'me.vlan',
                'me.description',
                { count => { distinct => 'me.ip' } },
                { count => 'ports.vlan' },
                # up, down and shutdown as on the Ports tab, whose icons also show
                # blocking, error disabled and free
                \q{count(port.port) FILTER (WHERE port.up_admin = 'up' AND port.up IN ('up', 'dormant'))},
                \q{count(port.port) FILTER (WHERE port.up_admin = 'up' AND (port.up IN ('up', 'dormant')) IS NOT TRUE)},
                \q{count(port.port) FILTER (WHERE port.up_admin IS DISTINCT FROM 'up')},
            ],
            as       => [qw/ vlan description dcount pcount ports_up ports_down ports_shutdown /],
            group_by => [qw/ me.vlan me.description /],
        }
    )->hri->all;

    return unless scalar @results;

    if ( request->is_ajax ) {
        my $json = to_json (\@results);
        template 'ajax/report/vlaninventory.tt', { results => $json }, { layout => 'noop' };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/report/vlaninventory_csv.tt', { results => \@results }, { layout => 'noop' };
    }
};

register_report(
    {   category     => 'VLAN',
        tag          => 'vlanmultiplenames',
        label        => 'VLANs With Multiple Names',
        provides_csv => 1,
        api_endpoint => 1,
    }
);

get '/ajax/content/report/vlanmultiplenames' => require_login sub {
    my @results = schema(vars->{'tenant'})->resultset('DeviceVlan')->search(
        { 'me.description' => { '!=', 'NULL' },
          'me.vlan' => { '>' => 0 },
          'ports.vlan' => { '>' => 0 },
        },
        {   join   => { 'ports' => 'vlan_entry' },
            select => [
                'me.vlan',
                { count => { distinct => 'me.ip' } },
                { count => 'ports.vlan' },
                \q{ array_agg(DISTINCT me.description ORDER BY me.description) },
            ],
            as       => [qw/ vlan dcount pcount description /],
            group_by => [qw/ me.vlan /],
            having   => \q{ count (DISTINCT me.description) > 1 },
        }
    )->hri->all;

    return unless scalar @results;

    if ( request->is_ajax ) {
        my $json = to_json (\@results);
        template 'ajax/report/vlanmultiplenames.tt', { results => $json }, { layout => 'noop' };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/report/vlanmultiplenames_csv.tt', { results => \@results }, { layout => 'noop' };
    }
};

true;
