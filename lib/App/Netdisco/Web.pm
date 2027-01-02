package App::Netdisco::Web;

use Dancer ':syntax';
use Dancer::Plugin::Ajax;

use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;
use Dancer::Plugin::Swagger;

use Dancer::Error;
use Dancer::Continuation::Route::ErrorSent;

use URI ();
use HTTP::Status ();
use Socket6 (); # to ensure dependency is met
use HTML::Entities (); # to ensure dependency is met
use URI::Escape 'uri_escape_utf8';
use MIME::Base64 'encode_base64';
use Path::Class 'dir';
use Module::Load ();
use Data::Visitor::Tiny;
use Scalar::Util 'blessed';
use Storable 'dclone';
use URI::Based;

use App::Netdisco::Util::Web qw/
  add_query_params
  escape_results_token
  interval_to_daterange
  page_title
  pane_chrome
  pane_history_header
  request_is_api
  request_is_api_report
  request_is_api_search
  request_is_sidebar_link
  tacacs_startup_warning
/;
use App::Netdisco::Util::Permission 'permitted_by_acl';
use App::Netdisco::Util::Port 'device_acl_by_role_check';
use App::Netdisco::Util::PostgresFloor 'warn_postgres_floor_all_tenants';
use App::Netdisco::Util::SiteLocal qw/scan_shadowed_files site_local_paths/;
use App::Netdisco::Util::SNMPText 'scan_config_encoding';
use App::Netdisco::Util::Token 'is_old_session_key';

BEGIN {
  no warnings 'redefine';

  # https://github.com/PerlDancer/Dancer/issues/967
  *Dancer::_redirect = sub {
      my ($destination, $status) = @_;
      my $response = Dancer::SharedData->response;
      $response->status($status || 302);
      $response->headers('Location' => $destination);
  };

  # neater than using Dancer::Plugin::Res to handle JSON differently
  *Dancer::send_error = sub {
      my ($body, $status) = @_;
      if (request_is_api) {
        status $status || 400;
        $body = '' unless defined $body;
        Dancer::Continuation::Route::ErrorSent->new(
            return_value => to_json { error => $body, return_url => param('return_url') }
        )->throw;
      }
      Dancer::Continuation::Route::ErrorSent->new(
          return_value => Dancer::Error->new(
              message => $body,
              code => $status || 500)->render()
      )->throw;
  };

  # without a login, answer as if show_errors was off
  my $render_html = \&Dancer::Error::_render_html;
  *Dancer::Error::_render_html = sub {
      my $self = shift;
      return Dancer::Renderer->render_error($self->code)
        if setting('show_errors') and not App::Netdisco::Web::AuthN::may_see_error_details();
      return $self->$render_html(@_);
  };

  # behind_proxy is documented as a setting nobody needs, since
  # Plack::Middleware::ReverseProxy is always in the stack, but a site that
  # sets it makes Dancer answer with the X-Forwarded-For header verbatim, and
  # more than one proxy makes that a chain rather than an address. Take the
  # last element, as ReverseProxy does: anything left of it is client supplied.
  *Dancer::Request::address = sub {
      my $self = shift;
      return $self->env->{REMOTE_ADDR} unless setting('behind_proxy');
      my $forwarded = $self->forwarded_for_address;
      my ($client) = (defined $forwarded ? ($forwarded =~ m/([^,\s]+)\s*$/) : ());
      return ($client || $self->env->{REMOTE_ADDR});
  };

  # to insert /t/$tenant if set
  # which is fine for building links, but not fine for
  # comparison to request->path, because when is_forward() the
  # request->path is changed...
  *Dancer::Request::uri_for = sub {
    my ($self, $part, $params, $dont_escape) = @_;
    my $uri = $self->base;

    if (vars->{'tenant'}) {
        $part = '/t/'. vars->{'tenant'} . $part;
    }

    # Make sure there's exactly one slash between the base and the new part
    my $base = $uri->path;
    $base =~ s|/$||;
    $part =~ s|^/||;
    $uri->path("$base/$part");

    $uri->query_form($params) if $params;

    return $dont_escape ? uri_unescape($uri->canonical) : $uri->canonical;
  };

  # ...so here we are monkeypatching request->path as well
  *Dancer::Request::path = sub {
    die "path is accessor not mutator" if scalar @_ > 1;
    my $self = shift;
    $self->_build_path() unless $self->{path};

    if (vars->{'tenant'}) {
        my $path = $self->{path};
        my $base = setting('path');
        my $tenant = '/t/' . vars->{'tenant'};

        # only the start counts, as a port name may hold the same text
        my $prefix = (($base ne '/') ? $base : '') . $tenant;
        return $path if $path =~ m{^\Q$prefix\E(?:/|$)};

        $tenant = ($base . $tenant) if $base ne '/';
        $tenant .= '/' if $base eq '/';
        $path =~ s/^$base/$tenant/;

        return $path;
    }
    return $self->{path};
  };

  # cookies in the older format are refused
  *Dancer::Session::Cookie::_old_retrieve = sub { return };

  # the hooks that reset_all runs, of which one clears the session, do not run
  # while the last response is still marked as halted
  my $reset_all = \&Dancer::SharedData::reset_all;
  *Dancer::SharedData::reset_all = sub {
      Dancer::SharedData::reset_response();
      return $reset_all->(@_);
  };

  # implement same_site
  # from https://github.com/PerlDancer/Dancer-Session-Cookie/issues/20
  *Dancer::Session::Cookie::_cookie_params = sub {
      my $self     = shift;
      my $name     = $self->session_name;
      my $secure   = setting('session_secure');
      $secure = (request->env->{'psgi.url_scheme'} || '') eq 'https'
        if ($secure || '') =~ m/\A\s*auto\s*\z/i;
      my %cookie   = (
          name      => $name,
          value     => $self->_cookie_value,
          path      => setting('session_cookie_path') || '/',
          domain    => setting('session_domain'),
          secure    => $secure,
          http_only => setting("session_is_http_only") // 1,
          same_site => setting("session_same_site"),
      );
      # no expires here: session_expires is enforced on the server, and a date
      # would keep the cookie after the browser closes
      return %cookie;
  };

  # 0 is no limit, as in other settings, and true is the default
  my $expires_as_duration = \&Dancer::Session::Cookie::_session_expires_as_duration;
  *Dancer::Session::Cookie::_session_expires_as_duration = sub {
      my $setting = setting('session_expires') or return;
      return 86_400 if $setting eq '1';
      my $duration = $expires_as_duration->(@_);
      return ($duration > 0 ? $duration : undef);
  };
}

# before AuthN, because hooks run in the order their modules load and a token
# ACL's rules can contain group:<name>, which resolves through host_groups
use App::Netdisco::Web::ManagedConfig;
use App::Netdisco::Web::AuthN;
use App::Netdisco::Web::Static;
use App::Netdisco::Web::Theme;
use App::Netdisco::Web::Search;
use App::Netdisco::Web::Device;
use App::Netdisco::Web::Report;
use App::Netdisco::Web::API::Objects;
use App::Netdisco::Web::API::Queue;
use App::Netdisco::Web::API::Statistics;
use App::Netdisco::Web::API::User;
use App::Netdisco::Web::Health;
use App::Netdisco::Web::Metrics;
use App::Netdisco::Web::AdminTask;
use App::Netdisco::Web::TypeAhead;
use App::Netdisco::Web::PortControl;
use App::Netdisco::Web::Statistics;
use App::Netdisco::Web::Password;
use App::Netdisco::Web::CustomFields;
use App::Netdisco::Web::GenericReport;

sub _load_web_plugins {
  my $plugin_list = shift;

  foreach my $plugin (@$plugin_list) {
      $plugin =~ s/^X::/+App::NetdiscoX::Web::Plugin::/;
      $plugin = 'App::Netdisco::Web::Plugin::'. $plugin
        if $plugin !~ m/^\+/;
      $plugin =~ s/^\+//;

      $ENV{ND2_LOG_PLUGINS} && debug "loading web plugin $plugin";

      # support for loading a plugin twice
      my $inc_file = join( '/', split /::/, $plugin ) . '.pm';
      delete $INC{ $inc_file };

      Module::Load::load $plugin;
  }
}

if (setting('web_plugins') and ref [] eq ref setting('web_plugins')) {
    _load_web_plugins( setting('web_plugins') );
}

if (setting('extra_web_plugins') and ref [] eq ref setting('extra_web_plugins')) {
    unshift @INC, dir(($ENV{NETDISCO_HOME} || $ENV{HOME}), 'site_plugins')->stringify;
    _load_web_plugins( setting('extra_web_plugins') );
}

foreach my $tag (keys %{ setting('_admin_tasks') }) {
    my $code = sub {
        # trick the ajax into working as if this were a tabbed page
        params->{tab} = $tag;

        var(nav => 'admin');
        template 'admintask', {
          task => setting('_admin_tasks')->{ $tag },
        }, { layout => 'main' };
    };

    if (setting('_admin_tasks')->{ $tag }->{ 'roles' }) {
        get "/admin/$tag" => require_any_role setting('_admin_tasks')->{ $tag }->{ 'roles' } => $code;
    }
    else {
        get "/admin/$tag" => require_role admin => $code;
    }
}


# after plugins are loaded, add our own template path
push @{ config->{engines}->{netdisco_template_toolkit}->{INCLUDE_PATH} },
     setting('views');

# Confirms the CSV plugin mapping in share/config.yml is still in force.
# Warns rather than dies: a misconfiguration should not become an outage.
warning 'the CSV template plugin is not App::Netdisco::Template::Plugin::CSV.'
      . ' CSV downloads may no longer be neutralized against formula injection'
  unless ((config->{engines}->{netdisco_template_toolkit}->{PLUGINS} || {})
            ->{csv} || '') eq 'App::Netdisco::Template::Plugin::CSV';

# sort the reports which have been loaded, by their label
foreach my $cat (@{ setting('_report_order') }) {
    setting('_reports_menu')->{ $cat } ||= [];
    setting('_reports_menu')->{ $cat }
      = [ sort { setting('_reports')->{$a}->{'label'}
                 cmp
                 setting('_reports')->{$b}->{'label'} }
          @{ setting('_reports_menu')->{ $cat } } ];
}

# any template paths in deployment.yml (should override plugins)
if (setting('template_paths') and ref [] eq ref setting('template_paths')) {
    if (setting('site_local_files')) {
      push @{setting('template_paths')},
         dir(($ENV{NETDISCO_HOME} || $ENV{HOME}), 'nd-site-local', 'share')->stringify,
         dir(($ENV{NETDISCO_HOME} || $ENV{HOME}), 'nd-site-local', 'share', 'views')->stringify;
    }
    unshift @{ config->{engines}->{netdisco_template_toolkit}->{INCLUDE_PATH} },
      @{setting('template_paths')};
}

# here rather than earlier because template_paths is only resolved above
foreach my $finding (scan_shadowed_files(
  { paths => [ site_local_paths() ], startup => 1 })) {
    warning sprintf
      '%s predates %s. Run "netdisco-do checksitelocal" for details.',
      $finding->{path}, $finding->{release};
}

warn_postgres_floor_all_tenants(sub { warning shift });

warning 'Your configuration contains text that looks garbled. Run "netdisco-do checkencoding" for details.'
  if scan_config_encoding(config());

if (my $tacacs_warning = tacacs_startup_warning()) {
    warning $tacacs_warning;
}

# after template_paths, which decides where site-local themes can live
App::Netdisco::Web::Theme::resolve_configured_theme();

# load cookie key from database
setting('session_cookie_key' => undef);
setting('session_cookie_key' => 'this_is_for_testing_only')
  if $ENV{HARNESS_ACTIVE};
eval {
  my $sessions = schema('netdisco')->resultset('Session');
  my $skey = $sessions->find({id => 'dancer_session_cookie_key'});
  setting('session_cookie_key' => $skey->get_column('a_session')) if $skey;
};
warning 'The key for web sessions is in an older format and should be replaced.'
  .' Run netdisco-deploy and update the database schema (or with Docker, update the images'
  .' and recreate the containers), then restart netdisco-web.'
  if is_old_session_key(setting('session_cookie_key'));
Dancer::Session::Cookie::init(session);

# workaround for https://github.com/PerlDancer/Dancer/issues/935
hook after_error_render => sub { setting('layout' => 'main') };

# A route that dies is rendered by Dancer::Error as an HTML page, whatever the
# client asked for, so an API client that sent Accept: application/json got
# markup to parse. send_error is already JSON for the API (see above); this is
# the path that does not go through it. The body names the status only: the
# exception text stays in the log, as show_errors keeps it out of the page.
hook after_error_render => sub {
    my $response = shift;
    return unless request_is_api;
    $response->content_type('application/json');
    $response->content(to_json {
      error => lc HTTP::Status::status_message($response->status || 500),
      return_url => param('return_url'),
    });
};

# build list of port detail columns
{
  my @port_columns =
    sort { $a->{idx} <=> $b->{idx} }
    map  {{ name => $_, %{ setting('sidebar_defaults')->{'device_ports'}->{$_} } }}
    grep { $_ =~ m/^c_/ } keys %{ setting('sidebar_defaults')->{'device_ports'} };

  splice @port_columns, setting('device_port_col_idx_right') + 1, 0,
    grep {$_->{position} eq 'right'} @{ setting('_extra_device_port_cols') };
  splice @port_columns, setting('device_port_col_idx_mid') + 1, 0,
    grep {$_->{position} eq 'mid'}   @{ setting('_extra_device_port_cols') };
  splice @port_columns, setting('device_port_col_idx_left') + 1, 0,
    grep {$_->{position} eq 'left'}  @{ setting('_extra_device_port_cols') };

  set('port_columns' => \@port_columns);

  # update sidebar_defaults so hooks scanning params see new plugin cols
  setting('sidebar_defaults')->{'device_ports'}->{ $_->{name} } = $_
    for @port_columns;
}

# build lookup for tenancies
{
    set('tenant_data' => {
        map { ( $_->{tag} => { displayname => $_->{'displayname'},
                               tag => $_->{'tag'},
                               path => config->{'url_base'}->with("/t/$_->{tag}")->path } ) }
            @{ setting('tenant_databases') },
            { tag => 'netdisco', displayname => (setting('database')->{displayname} || 'Default') }
    });
    config->{'tenant_data'}->{'netdisco'}->{'path'}
      = URI::Based->new((config->{path} eq '/') ? '' : config->{path})->path;
    set('tenant_tags' => [  map { $_->{'tag'} }
                           sort { $a->{'displayname'} cmp $b->{'displayname'} }
                                values %{ config->{'tenant_data'} } ]);
}

hook 'before' => sub {
  my $key = request->path;
  if (param('tab') and ($key !~ m/ajax/)) {
      $key .= ('/' . param('tab'));
  }
  # anchored, and across lines
  $key =~ s|\A.*/(\w+)/(\w+)$|${1}_${2}|s;

  # the admin pages are served from /admin/<task> but their sidebar options
  # are configured, and read by the sidebar templates, under admintask_<task>
  $key =~ s/^admin_/admintask_/;

  var(sidebar_key => $key);

  # trim whitespace, one end at a time
  if (param('q')) {
    params->{'q'} =~ s/^\s+//;
    params->{'q'} =~ s/\s+$//;
  }

  # copy sidebar defaults into vars so we can mess about with it
  foreach my $sidebar (keys %{setting('sidebar_defaults')}) {
    vars->{'sidebar_defaults'}->{$sidebar} = { map {
      ($_ => setting('sidebar_defaults')->{$sidebar}->{$_}->{'default'})
    } keys %{setting('sidebar_defaults')->{$sidebar}} };
  }
};

# swagger submits "false" params whereas web UI does not - remove them
# so that code testing for param existence as truth still works.
hook 'before' => sub {
  return unless request_is_api_report or request_is_api_search;
  map {delete params->{$_} if params->{$_} eq 'false'} keys %{params()};
};

hook 'before_template' => sub {
  # search or report from navbar, or reset of sidebar, can ignore params
  return if param('firstsearch')
    or var('sidebar_key') !~ m/^\w+_\w+$/;

  # update defaults to contain the passed url params
  # (this follows initial copy from config.yml, then cookie restore)
  my $key = var('sidebar_key');
  my $defaults = var('sidebar_defaults')->{$key} || {};

  # An option missing from a form's address is a checkbox left unticked, but
  # one missing from a link (a bookmark, an external link, a search redirect)
  # is not a choice at all. Reading it as off blanked the sidebar: every Ports
  # column off, and "free if down for" fell back to its first choices, 1 day,
  # which the Ports tab then saved in its cookie. A link sets what it names.
  my $from_link = request_is_sidebar_link($key);

  # A link to a port (f) wants that port, so a saved "Not" or "Partial Match"
  # is left out. "Not" would show every port but the one the link is for.
  @$defaults{qw/invert partial/} = ()
    if $from_link and $key eq 'device_ports' and length(param('f') // '');

  foreach my $opt (keys %$defaults) {
      next if $from_link and not defined param($opt);
      $defaults->{$opt} = param($opt);
  }
};

hook 'before_template' => sub {
    my $tokens = shift;

    # quick b64 encode
    $tokens->{atob} = sub { encode_base64(shift, '') };

    # allow portable static content
    $tokens->{uri_base} = request->base->path
      if request->base->path ne '/';
    $tokens->{uri_base} .= ('/t/'. uri_escape_utf8(vars->{'tenant'}))
      if vars->{'tenant'};

    # cache-busting suffix for the stylesheets and scripts in the layout.
    # bin/netdisco-web-fg asks browsers to hold css, javascript, images and
    # fonts for a day without revalidating, and the filenames never carry a
    # version, so after an upgrade a returning visitor renders the new markup
    # with the previous release's stylesheet until that day is up.
    $tokens->{asset_version} = ($App::Netdisco::VERSION || 'HEAD');

    # allow portable dynamic content
    $tokens->{uri_for} = sub { uri_for(@_)->path_query };

    # current query string to all resubmit from within ajax template
    my $queryuri = URI->new();
    add_query_params($queryuri, map {($_ => param($_))}
      grep {$_ ne 'return_url'} keys %{params()});
    $tokens->{my_query} = $queryuri->query();

    # hide custom fields according to only/no settings
    $tokens->{permitted_by_acl} = sub { permitted_by_acl(@_) };

    # access to logged in user's roles (modulo RBAC)
    # role will be "admin" "port_control" "radius" or "ldap"
    $tokens->{user_has_role} = sub {
        my ($role, $device) = @_;
        return false unless $role;

        return user_has_role($role) if $role ne 'port_control';
        return false unless user_has_role('port_control');
        return true if not $device;

        my $user = logged_in_user or return false;
        return device_acl_by_role_check($device, $user);
    };

    # create date ranges from within templates
    $tokens->{to_daterange}  = sub { interval_to_daterange(@_) };

    # data structure for DataTables records per page menu
    $tokens->{table_showrecordsmenu} =
      to_json( setting('table_showrecordsmenu') );

    # linked searches will use these default url path params
    foreach my $sidebar_key (keys %{ var('sidebar_defaults') }) {
        my ($mode, $report) = ($sidebar_key =~ m/(\w+)_(\w+)/);
        if ($mode =~ m/^(?:search|device)$/) {
            $tokens->{$sidebar_key} = uri_for("/$mode", {tab => $report});
        }
        elsif ($mode =~ m/^report$/) {
            $tokens->{$sidebar_key} = uri_for("/$mode/$report");
        }
        elsif ($mode =~ m/^admintask$/) {
            $tokens->{$sidebar_key} = uri_for("/$mode/$report");
        }

        # a saved "Not" in a link to a port would open every port but that one
        my %options = %{ var('sidebar_defaults')->{$sidebar_key} };
        delete @options{qw/invert partial/} if $sidebar_key eq 'device_ports';
        add_query_params($tokens->{$sidebar_key}, %options);

        # fix Plugin Template Variables to be only path+query
        $tokens->{$sidebar_key} = $tokens->{$sidebar_key}->path_query;
    }

    # helper from NetAddr::MAC for the MAC formatting
    $tokens->{mac_format_call} = 'as_'. lc(param('mac_format'))
      if param('mac_format');

    # allow very long lists of ports
    $Template::Directive::WHILE_MAX = 10_000;

    # allow hash keys with leading underscores
    $Template::Stash::PRIVATE = undef;
};

# The report and search templates embed their result set as a JavaScript
# literal inside a <script> element, which they must opt out of AutoFilter to
# do. Escaping happens here rather than in each of the templates so that a
# site-local template or a third-party report plugin gets it too, without its
# author having to know.
hook 'before_template' => sub {
    escape_results_token( shift );
};

# prevent Template::AutoFilter taking action on CSV output
sub _set_auto_filter {
    my $filter = shift;
    my $template_engine = engine 'template';
    return if ($template_engine->{config}->{AUTO_FILTER} || '') eq $filter;

    $template_engine->{config}->{AUTO_FILTER} = $filter;
    $template_engine->init();
}
# set for every page, so that a failed CSV template does not affect the next one
hook 'before_template' => sub {
    my $is_csv = (not request->is_ajax
        and header('Content-Type')
        and header('Content-Type') eq 'text/comma-separated-values');
    _set_auto_filter($is_csv ? 'none' : 'html_entity');
};
hook 'after_template_render' => sub { _set_auto_filter('html_entity') };

# support for report api which is basic table result in json
#
# The branch is chosen on the presence of the token, not its value. The second
# branch was written for node search, which now answers the API itself. It
# stays for other plugins that render without a `results` token. Creating the
# key here or in any earlier hook silently moves them onto the first branch and
# empties the response, as it did for node search: #732 in 2020, #1649 in 2026.
hook before_layout_render => sub {
  my ($tokens, $html_ref) = @_;
  return unless request_is_api_report or request_is_api_search;

  if (ref {} eq ref $tokens and exists $tokens->{results}) {
      ${ $html_ref } = to_json $tokens->{results};
  }
  elsif (ref {} eq ref $tokens) {
      map {delete $tokens->{$_}}
           grep {not blessed $tokens->{$_} or not $tokens->{$_}->isa('App::Netdisco::DB::ResultSet')}
                keys %$tokens;

      visit( $tokens, sub {
          my ( $key, $valueref ) = @_;
          $$valueref = [$$valueref->hri->all]
            if blessed $$valueref and $$valueref->isa('App::Netdisco::DB::ResultSet');
      });

      ${ $html_ref } = to_json $tokens;
  }
  else {
      ${ $html_ref } = '[]';
  }
};

# workaround for Swagger plugin weird response body
hook 'after' => sub {
    my $r = shift; # a Dancer::Response

    if (request->path =~ m{/swagger\.json} and
        request->path eq uri_for('/swagger.json')->path
          and ref {} eq ref $r->content) {
        my $spec = dclone $r->content;

        if (vars->{'tenant'}) {
            my $base = setting('path');
            my $tenant = '/t/' . vars->{'tenant'};
            $tenant = ($base . $tenant) if $base ne '/';
            $tenant .= '/' if $base eq '/';

            foreach my $path (sort keys %{ $spec->{paths} }) {
                (my $newpath = $path) =~ s/^$base/$tenant/;
                $spec->{paths}->{$newpath} = delete $spec->{paths}->{$path};
            }
        }

        $r->content( to_json( $spec ) );
        header('Content-Type' => 'application/json');
    }

    # the token is checked on every call, so no session cookie is needed
    delete $r->{_cookies}->{ setting('session_name') || 'dancer.session' }
      if vars->{'api_token_login'} or request_is_api;

    # instead of setting serialiser
    # and also to handle some plugins just returning undef if search fails
    if (request_is_api) {
        header('Content-Type' => 'application/json');
        $r->content( $r->content || '[]' );
    }
};

# setup for swagger API
my $swagger = Dancer::Plugin::Swagger->instance;
my $swagger_doc = $swagger->doc;

$swagger_doc->{consumes} = 'application/json';
$swagger_doc->{produces} = 'application/json';
$swagger_doc->{tags} = [
  {name => 'General',
    description => 'Log in/out and health checks'},
  {name => 'Search',
    description => 'Search Operations'},
  {name => 'Objects',
    description => 'Device, Port, and associated Node Data'},
  {name => 'Reports',
    description => 'Canned and Custom Reports'},
  {name => 'Queue',
    description => 'Operations on the Job Queue'},
];

$swagger_doc->{securityDefinitions} = {
  APIKeyHeader =>
    { type => 'apiKey', name => 'Authorization', in => 'header' },
  BasicAuth =>
    { type => 'basic'  },
};
$swagger_doc->{security} = [ { APIKeyHeader => [] } ];

if (setting('trust_x_remote_user')) {
    foreach my $path (keys %{ $swagger_doc->{paths} }) {
        foreach my $method (keys %{ $swagger_doc->{paths}->{$path} }) {
            unshift @{ $swagger_doc->{paths}->{$path}->{$method}->{parameters} }, {
              name => 'X-REMOTE_USER',
              description => 'API client user name',
              in => 'header',
              required => false,
              type => 'string',
            };
        }
    }
}

# manually install Swagger UI routes because plugin doesn't handle non-root
# hosting, so we cannot use show_ui(1)
my $swagger_base = config->{plugins}->{Swagger}->{ui_url};

get $swagger_base => sub {
    Dancer::Plugin::Swagger->instance->doc->{schemes} = [ request->scheme ];
    redirect uri_for($swagger_base)->path . '/';
};

get $swagger_base.'/' => sub {
    Dancer::Plugin::Swagger->instance->doc->{schemes} = [ request->scheme ];
    # The ?url= this used to require was dropped with the guard that enforced
    # it: the 5.x page resolves its own definition. Reinstating either alone
    # makes the two routes redirect to each other, so they move together.
    template 'swagger-ui', {}, { layout => undef };
};

# omg the plugin uses system_path and we don't want to go there
get $swagger_base.'/**' => sub {
    Dancer::Plugin::Swagger->instance->doc->{schemes} = [ request->scheme ];
    my @path = @{ (splat())[0] };

    # Netdisco serves its own entry point, so nothing under swagger-ui/ answers
    # for index.html. Answered rather than left to 404 because deployments and
    # bookmarks link to it.
    return redirect uri_for($swagger_base)->path . '/'
      if @path == 1 and $path[0] eq 'index.html';

    # this route needs no login, so answer without an error page
    if ((grep { m/\A\.{1,2}\z/ } @path)
        or not -f path(setting('public'), 'swagger-ui', @path)) {
        status 'not_found';
        return '';
    }

    send_file( join '/', 'swagger-ui', @path );
};

# htmx applies a <title> found at the top level of a swapped response, the
# HX-Push-Url and HX-Replace-Url headers to the address bar, and an element
# carrying hx-swap-oob to whatever in the page has that id, so the chrome
# around a pane comes from the response rather than from the browser reading
# the page the fragment replaces.
hook 'after' => sub {
    my $r = shift; # a Dancer::Response

    # htmx sends this on every request it makes, and htmx is the only thing
    # that acts on the title, so it is a closer guard than X-Requested-With.
    # It also keeps the title away from the CSV download of a report and from
    # the API endpoints, which forward to these same paths.
    #
    # Read from the PSGI environment because request->header cannot be relied
    # on: Dancer::Request::is_ajax carries the same workaround, for headers
    # that Plack::Builder leaves unset, and netdisco-web-fg builds its app
    # that way.
    return unless request->env->{'HTTP_HX_REQUEST'};
    return unless $r->status and $r->status =~ m/^2\d\d$/;

    # the pane routes alone. Their two-segment shape is what excludes the
    # report data and connected-node endpoints, neither of which replaces a
    # pane and both of which would set the title wrongly.
    my ($page, $tab) =
      (request->path =~ m{/ajax/content/(device|search|report|admin)/(\w+)$})
        or return;

    $r->header( pane_history_header($page, $tab) );

    # A tenant URL reaches its pane by forward, and Dancer runs this hook once
    # for the inner request and again for the response it rebuilds from it.
    # Without this the pane carries two titles, htmx lifts only the first, and
    # the second is swapped into the pane as an element, which also makes an
    # empty result set stop looking empty; the chrome would swap twice over
    # itself. The header above needs no guard: setting it twice leaves one
    # header, where prepending twice leaves two of everything.
    return if var('nd_fragment_chrome');
    var('nd_fragment_chrome' => 1);

    my $title = page_title($page, $tab) || '';
    my $chrome = pane_chrome($page, $tab);
    return unless length $title or length $chrome;

    # htmx only lifts a title that is a direct child of the fragment, so this
    # goes first and nothing may wrap it. The chrome follows for the same
    # reason: an out-of-band element is swapped from the top level of the
    # fragment, which is also where htmx 4 will want its <hx-partial>.
    $r->content(
      (length $title
        ? ('<title>'. HTML::Entities::encode_entities($title) .'</title>') : '')
      . $chrome . ($r->content || ''));
};

# remove empty lines from CSV response
# this makes writing templates much more straightforward!
hook 'after' => sub {
    my $r = shift; # a Dancer::Response

    if ($r->content_type and $r->content_type eq 'text/comma-separated-values') {
        my @newlines = ();
        my @lines = split m/\n/, $r->content;

        foreach my $line (@lines) {
            push @newlines, $line if $line !~ m/^\s*$/;
        }

        $r->content(join "\n", @newlines);
    }
};

# support for tenancies

# the segment is echoed back into the page as uri_base, which the layout and
# the SNMP panes emit unfiltered, so only a configured tag may set it.
sub _tenant_is_configured {
    my $tenant = shift;
    return 0 unless defined $tenant;
    return scalar grep { defined $_ and $_ eq $tenant }
                       @{ setting('tenant_tags') || [] };
}

any qr{^/t/(?<tenant>[^/]+)/?$} => sub {
    my $capture = captures;
    pass if vars->{'tenant'} or not _tenant_is_configured($capture->{'tenant'});
    var tenant => $capture->{'tenant'};
    forward '/';
};
# one tenant for each request
any '/t/*/**' => sub {
    my ($tenant, $path) = splat;
    pass if vars->{'tenant'} or not _tenant_is_configured($tenant);
    var tenant => $tenant;
    forward (join '/', '', @$path, (request->path =~ m{/$} ? '' : ()));
};

# /ajax/ is excluded so a non-XHR request to one falls through to no route at
# all. Dancer caches the route it matched, keyed on the path alone, so letting
# this one answer would make that path 404 for every later XHR.
any qr{^(?!/ajax/).*} => sub {
    # an unknown /api path, or a known one with the wrong method, would get
    # the HTML not-found page, even with Accept: application/json
    send_error('not found', 404) if request_is_api;

    var('notfound' => true);
    status 'not_found';
    template 'index', {}, { layout => 'main' };
};

true;
