package App::Netdisco::Web::Device;

use Dancer ':syntax';
use Dancer::Plugin::Ajax;
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use URI ();
use URL::Encode 'url_params_mixed';
use App::Netdisco::Util::Device 'match_to_setting';
use App::Netdisco::Util::Web qw/add_query_params device_display_name request_is_sidebar_link/;

# build view settings for port connected nodes and devices
set('connected_properties' => [
  sort { $a->{idx} <=> $b->{idx} }
  map  {{ name => $_, %{ setting('sidebar_defaults')->{'device_ports'}->{$_} } }}
  grep { $_ =~ m/^n_/ } keys %{ setting('sidebar_defaults')->{'device_ports'} }
]);

set('port_display_properties' => [
  sort { $a->{idx} <=> $b->{idx} }
  map  {{ name => $_, %{ setting('sidebar_defaults')->{'device_ports'}->{$_} } }}
  grep { $_ =~ m/^p_/ } keys %{ setting('sidebar_defaults')->{'device_ports'} }
]);

hook 'before_template' => sub {
  my $tokens = shift;

  my $defaults = var('sidebar_defaults')->{'device_ports'}
    or return;

  # override ports form defaults with cookie settings
  # always do this so that embedded links to device ports page have user prefs
  if (param('reset')) {
    cookie('nd_ports-form' => '', expires => '-1 day');
  }
  elsif (my $cookie = cookie('nd_ports-form')) {
    my $cdata = url_params_mixed($cookie);

    if ($cdata and (ref {} eq ref $cdata)) {
      foreach my $key (keys %{ $defaults }) {
        $defaults->{$key} = $cdata->{$key};
      }
    }
  }

  # used in the device search sidebar template to set selected items, and in
  # the Ports sidebar, which shows every port state unless the address names
  # some (so that a link can open the tab on only the free ports, say)
  foreach my $opt (qw/hgroup lgroup port_state/) {
      my $p = (ref [] eq ref param($opt) ? param($opt)
                                          : (param($opt) ? [param($opt)] : []));
      $tokens->{"${opt}_lkp"} = { map { $_ => 1 } @$p };
  }

  return if param('reset')
    or not var('sidebar_key') or (var('sidebar_key') ne 'device_ports');

  # a link names only some options, or none, and saving it would store the
  # rest as blank for the next visit; the form the tab then submits saves the
  # whole view
  return if request_is_sidebar_link('device_ports');

  # update cookie from params we just recieved in form submit
  my $uri = URI->new();
  add_query_params($uri, map {($_ => param($_))} keys %{ $defaults });
  cookie('nd_ports-form' => $uri->query(), expires => '365 days');
};

# A tab whose render_if declines this device has no pane on the page, so a
# request for it opens Details instead.
sub visible_device_tab {
  my ($tag, $device) = @_;
  my ($tab) = grep { $_->{tag} eq $tag } @{ setting('_device_tabs') || [] };
  return $tag unless $tab;
  my $render_if = $tab->{render_if};
  my $shown = (ref $render_if eq 'CODE') ? $render_if->($device) : $render_if;
  return $shown ? $tag : 'details';
}

# An explicit request for a hidden tab is redirected, not rewritten in place:
# a rewrite makes htmx push a history entry whose Back target is the hidden
# tab's own URL, which reloads into the same rewrite.
sub tab_redirect_needed {
  my ($requested, $device) = @_;
  return 0 unless defined $requested and length $requested;
  return visible_device_tab($requested, $device) ne $requested ? 1 : 0;
}

# Only the query string is carried over: params() also holds route captures
# (splat, from the tenant forward) and what hooks add, such as return_url.
sub device_details_redirect_path {
  return uri_for('/device', { %{ params('query') }, tab => 'details' })->path_query;
}

# A link that matched no IP address or DNS name as written may hold the
# device's own name (device.name, the SNMP sysName), or a DNS name in another
# case. It is redirected to the IP address, as the tabs look q up by rules of
# their own, which take % and _ as wildcards. A shared name goes to Search.
sub device_name_redirect_path {
  my ($devices, $q) = @_;
  return undef unless defined $q and length $q and not ref $q;

  my @named = $devices->search(
    \[ 'lower(me.name) = lower(?) OR lower(me.dns) = lower(?)', $q, $q ],
    { select => [\'host(me.ip)'], as => ['ip'], rows => 2 },
  )->all;
  return undef unless scalar @named;

  return uri_for('/search', { tab => 'device', q => $q })->path_query
    if scalar @named > 1;
  return uri_for('/device', { %{ params('query') }, q => $named[0]->ip })->path_query;
}

get '/device' => require_login sub {
    my $q = param('q');
    my $devices = schema(vars->{'tenant'})->resultset('Device');

    # we are passed either dns or ip
    my $dev = $devices->search({
        -or => [
            \[ 'host(me.ip) = ?' => [ bind_value => $q ] ],
            'me.dns' => $q,
        ],
    });

    if ($dev->count == 0) {
        my $by_name = device_name_redirect_path($devices, $q);
        return redirect $by_name if $by_name;
        return redirect uri_for('/', {nosuchdevice => 1, device => $q})->path_query;
    }

    my $first = $dev->first;

    if (tab_redirect_needed(params->{'tab'}, $first)) {
        return redirect device_details_redirect_path();
    }

    params->{'tab'} = visible_device_tab(params->{'tab'} || 'details', $first);
    template 'device', {
      netdisco_device => $first,
      display_name => device_display_name($first),
      device_count => schema(vars->{'tenant'})->resultset('Device')->count(),
      lgroup_list => [ schema(vars->{'tenant'})->resultset('Device')->get_distinct_col('location') ],
      hgroup_list => setting('host_group_displaynames'),
      device => params->{'tab'},
    }, { layout => 'main' };
};

true;
