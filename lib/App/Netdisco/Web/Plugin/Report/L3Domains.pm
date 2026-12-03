package App::Netdisco::Web::Plugin::Report::L3Domains;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::L3Domain qw/vrf_attrs l3_domain_label l3_domain_labels l3_domain_label_attrs
  attach_domain_labels/;

register_report(
    {   category     => 'IP',
        tag          => 'l3domains',
        label        => 'L3 Domains',
        provides_csv => 1,
        api_endpoint => 1,
        api_parameters => [
          domain => {
            description => 'Comma-separated L3 domain ids whose member devices and VRFs to list',
          },
        ],
    }
);

# names repeat across domains, so a domain is chosen by id; 0 is the default
# table and has no members
sub domain_ids {
    my $param = shift;
    my @given = map { split /,/ } grep { defined } ( ref [] eq ref $param ? @$param : ($param) );
    my %seen;
    return [ grep { not $seen{$_}++ }
             map  { 0 + $_ }
             grep { /^\s*[1-9][0-9]{0,8}\s*$/ } @given ];
}

# the reportLink renderer sends "blank" for a row with no domain, so a "not
# grouped" link asks for the VRFs that have no member row
sub wants_ungrouped {
    my $param = shift;
    my @given = map { split /,/ } grep { defined } ( ref [] eq ref $param ? @$param : ($param) );
    return scalar grep { /^\s*blank\s*$/ } @given;
}

sub domain_lookup {
    return { map { ($_ => 1) } @{ domain_ids(shift) } };
}

# the page loads its content by submitting the sidebar form, so ?domain= has to
# arrive as selected options of the form's select
hook 'before_template' => sub {
    my $tokens = shift;
    my $page = uri_for('/report/l3domains')->path;
    my $content = uri_for('/ajax/content/report/l3domains')->path;
    return unless request->path eq $page or index(request->path, $content) == 0;

    $tokens->{l3domain_lkp} = domain_lookup( param('domain') );
    $tokens->{l3domain_ungrouped} = wants_ungrouped( param('domain') ) ? 1 : 0;
    $tokens->{l3domain_list} = [ with_missing_domains( domain_ids( param('domain') ), _summary() ) ]
      if request->path eq $page;
};

# a link can outlive its domain (a regroup deletes emptied ones); without an
# option for the id the form would send no domain and show the whole report
sub with_missing_domains {
    my ($ids, @listed) = @_;
    my %listed = map { ($_->{id} => 1) } @listed;
    return ( ( map { { id => $_, name => '', label => "L3 domain $_ (does not exist)" } }
               grep { not $listed{$_} } @$ids ), @listed );
}

sub _summary {
    return summary_rows( schema(vars->{'tenant'})->resultset('L3Domain')->search(
        { 'me.id' => { '!=' => 0 } },
        {   %{ l3_domain_label_attrs() },
            having   => \q{count(members.ip) > 0},
            order_by => [qw/ me.name me.id /],
        }
    )->hri->all );
}

# the sidebar needs only the id to link and the label to show; the key and
# reason are inputs to the label and must not travel on
sub summary_rows {
    return map { { id => $_->{id}, name => $_->{name},
                   label => l3_domain_label( $_->{name}, $_->{inferred_name}, $_->{reason} ) } } @_;
}

# every named VRF, placed in a domain or not, so the report can show why a VRF
# did not join the domain an operator expected
sub vrf_search {
    my ($ids, $ungrouped) = @_;
    my $where = { 'me.vrf' => { '!=' => '' } };
    if ($ungrouped and scalar @$ids) {
        $where->{-or} = [ { 'l3_member.domain_id' => { -in => $ids } }, { 'l3_member.domain_id' => undef } ];
    }
    elsif ($ungrouped) {
        $where->{'l3_member.domain_id'} = undef;
    }
    elsif (scalar @$ids) {
        $where->{'l3_member.domain_id'} = { -in => $ids };
    }
    return ( $where, vrf_attrs( [qw/ domain.name domain.id me.ip me.vrf /] ) );
}

get '/ajax/content/report/l3domains' => require_login sub {
    my @found = schema(vars->{'tenant'})->resultset('DeviceVrf')
        ->search( vrf_search( domain_ids( param('domain') ), wants_ungrouped( param('domain') ) ) )->hri->all;

    return unless scalar @found;

    my %ids = map { $_->{domain_id} => 1 } grep { defined $_->{domain_id} } @found;
    my $results = attach_domain_labels( \@found,
        l3_domain_labels( schema(vars->{'tenant'}), [ sort { $a <=> $b } keys %ids ] ) );

    if ( request->is_ajax ) {
        template 'ajax/report/l3domains.tt', { results => to_json($results) }, { layout => 'noop' };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/report/l3domains_csv.tt', { results => $results }, { layout => 'noop' };
    }
};

true;
