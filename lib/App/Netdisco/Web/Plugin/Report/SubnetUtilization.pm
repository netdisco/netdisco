package App::Netdisco::Web::Plugin::Report::SubnetUtilization;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::L3Domain 'results_span_domains';

register_report({
  category     => 'IP',
  tag          => 'subnets',
  label        => 'Subnet Utilization',
  provides_csv => 1,
  api_endpoint => 1,
  api_parameters => [
    subnet => {
      description => 'IP Prefix to search',
      default => '0.0.0.0/32',
    },
    daterange => {
      description => 'Date range to search, "YYYY-MM-DD to YYYY-MM-DD" (default all dates)',
    },
    age_invert => {
      description => 'Results should NOT be within daterange',
      type => 'boolean',
      default => 'false',
    },
  ],
});

get '/ajax/content/report/subnets' => require_login sub {
    my $subnet = param('subnet') || '0.0.0.0/32';
    my $agenot = param('age_invert') || '0';

    # no clock here: the web server's date can be behind the database's
    my $daterange = param('daterange') || '1970-01-01 to 9999-12-31';
    my ( $start, $end ) = $daterange =~ /(\d+-\d+-\d+)/gmx;
    $start = $start . ' 00:00:00';
    $end   = $end . ' 23:59:59';

    my @results = schema(vars->{'tenant'})->without_jit(sub {
      schema(vars->{'tenant'})->resultset('Virtual::SubnetUtilization')
        ->search(undef,{
          bind => [ $subnet, $start, $end, $start, $subnet, $start, $start ],
        })->hri->all;
    });

    return unless scalar @results;
    my $multi_domain = results_span_domains(\@results);

    if ( request->is_ajax ) {
        template 'ajax/report/subnets.tt',
          { results => \@results, multi_domain => $multi_domain }, { layout => 'noop' };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/report/subnets_csv.tt',
          { results => \@results, multi_domain => $multi_domain }, { layout => 'noop' };
    }
};

1;
