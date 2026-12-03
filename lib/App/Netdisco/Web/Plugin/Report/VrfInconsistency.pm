package App::Netdisco::Web::Plugin::Report::VrfInconsistency;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::L3Domain qw/l3_domain_labels/;

register_report(
    {   category     => 'IP',
        tag          => 'vrfinconsistency',
        label        => 'VRF Naming Inconsistencies',
        provides_csv => 1,
        api_endpoint => 1,
    }
);

# The view returns ids only: a label needs the domain's stored reason, which
# SQL does not parse. Ids with no label (a domain deleted mid-request) are
# skipped rather than shown as blanks.
sub label_inconsistency_rows {
    my ($rows, $labels) = @_;
    return [ map {
        my $row = $_;
        my @labeled = map { $labels->{$_} } grep { exists $labels->{$_} } @{ $row->{domain_ids} || [] };
        +{ %$row, domains => ( @labeled ? join( ', ', @labeled ) : undef ) };
    } @$rows ];
}

get '/ajax/content/report/vrfinconsistency' => require_login sub {
    my @results = schema(vars->{'tenant'})->resultset('Virtual::VrfInconsistency')
        ->search( undef, { order_by => [qw/ finding domain vrfs /] } )->hri->all;

    return unless scalar @results;

    my %ids = map { $_ => 1 } map { @{ $_->{domain_ids} || [] } } @results;
    my $labels = l3_domain_labels( schema(vars->{'tenant'}), [ sort { $a <=> $b } keys %ids ] );
    @results = @{ label_inconsistency_rows( \@results, $labels ) };

    if ( request->is_ajax ) {
        template 'ajax/report/vrfinconsistency.tt', { results => to_json(\@results) }, { layout => 'noop' };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/report/vrfinconsistency_csv.tt', { results => \@results }, { layout => 'noop' };
    }
};

true;
