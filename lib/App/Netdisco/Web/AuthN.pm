package App::Netdisco::Web::AuthN;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;
use Dancer::Plugin::Swagger;

use App::Netdisco; # a safe noop but needed for standalone testing
use App::Netdisco::Util::Token 'random_token';
use App::Netdisco::Util::Web qw/request_is_api peer_is_trusted_proxy trusted_client_address/;
use Digest::SHA 'sha256_hex';
use Encode 'encode_utf8';
use MIME::Base64;
use Socket qw/AF_INET AF_INET6 inet_pton/;
use Try::Tiny;
use URI::Based;

# text from the request, made safe to store in the user log
sub _loggable {
    my ($text, $length) = @_;
    return $text unless defined $text;
    $text = "$text";
    $text =~ s/[[:cntrl:]]//g;
    return substr($text, 0, $length);
}

# path_query drops a scheme and host, but leaves a leading "//" intact, and a
# browser reads that as a host rather than a path.
sub safe_return_url {
    my $back = (scalar URI::Based->new(shift)->path_query) || '/';
    $back =~ s{^/+}{/};
    $back = "/$back" if $back =~ m{^\?};
    # a path on this server only
    return (($back =~ m{\A/(?![/\\])}) ? $back : '/');
}

# ensure that regardless of where the user is redirected, we have a link
# back to the page they requested. The login page is excluded along with the
# front page: it is the one path a user leaves by using it, so returning them
# to it after a successful login is never what they wanted.
hook 'before' => sub {
    params->{return_url} ||= ((request->path ne uri_for('/')->path
                          and request->path ne uri_for('/login')->path)
      ? request->uri : uri_for(setting('web_home'))->path);
};

# With these the login does not depend on the session cookie or its SameSite
# setting.
sub _login_is_delegated {
    return scalar grep { setting($_) } qw/trust_x_remote_user trust_remote_user no_auth/;
}

# The name in a Host or Origin header, without the port, which some proxies drop.
sub _host_name {
    my $host = shift;
    return undef unless defined $host
      and $host =~ m{\A\s*(\[[0-9a-f:.]+\]|[^\s:/\@\[\]]+)(?::[0-9]+)?\s*\z}i;
    return lc $1;
}

# Why the request seems to come from another web site, or undef if it does not.
# Browsers send Sec-Fetch-Site over HTTPS, and Origin always. A client with
# neither is not a browser.
sub _cross_site_reason {
    my $site = request->env->{HTTP_SEC_FETCH_SITE};
    if (defined $site) {
        return undef if $site =~ m/\A(?:same-origin|none)\z/;
        return 'the browser says that another web site sent it';
    }

    my $origin = request->env->{HTTP_ORIGIN};
    return undef unless defined $origin;
    return 'the browser hides where it came from (Origin is "null"); if it was a page of'
      . ' Netdisco, look for a proxy that adds "Referrer-Policy: no-referrer"' if $origin eq 'null';

    my $sender = _host_name($origin =~ m{\Ahttps?://(.*)\z}is ? $1 : undef);
    my @own = grep { defined } map { _host_name($_) }
      request->env->{HTTP_HOST}, split(m/,/, (request->env->{HTTP_X_FORWARDED_HOST} || ''));
    return undef if defined $sender and scalar grep { $_ eq $sender } @own;

    return sprintf 'its Origin is "%s" and this server is "%s"; if that is the address'
      . ' of Netdisco, the proxy must pass on the Host header, or send X-Forwarded-Host',
      _loggable($origin, 200), _loggable(join(', ', @own), 200);
}

# Halts a request that seems to come from another web site.
sub _refuse_cross_site {
    my $is_api = shift;
    my $reason = _cross_site_reason() or return;

    warning sprintf '%s %s was refused: %s', request->method,
      _loggable(request->path, 200), $reason;
    my $message = 'Refused, because the request seems to come from another web site.'
      . ' The log of netdisco-web has the reason.';
    status 403;
    content_type($is_api ? 'application/json' : 'text/plain');
    return halt($is_api ? to_json { error => $message } : $message);
}

# for the login page too
hook 'before' => sub {
    return if request->method =~ m/\A(?:GET|HEAD|OPTIONS)\z/;
    # without delegation the API accepts only a token. Match the path alone:
    # request_is_api is also true for a login that asks for JSON
    return if not _login_is_delegated()
      and (index(request->path, uri_for('/api/')->path) == 0 or _is_tenant_api());
    return _refuse_cross_site(request_is_api or _is_tenant_api());
};

# used only when it comes from a listed proxy
sub _trusted_x_remote_user {
  return unless setting('trust_x_remote_user');

  my $remote_user = scalar request->header('X-REMOTE_USER');
  return unless $remote_user;

  # name the setting, as the user sees only the login page
  if (not peer_is_trusted_proxy()) {
      warning "X-REMOTE_USER was not used, because the request did not arrive"
        . " from an address named in trusted_proxies; list the proxy there"
        . " if one is in front of the web server";
      return;
  }

  # the web server joins repeated headers with a comma
  if ($remote_user =~ m/,/) {
      warning "X-REMOTE_USER was not used, because it holds a comma;"
        . " the proxy must send the header once, with one user name";
      return;
  }

  return $remote_user;
}

# try to find a valid username according to headers
# or configuration settings
sub _get_delegated_authn_user {
  my $username = undef;

  if (my $remote_user = _trusted_x_remote_user()) {
      ($username = $remote_user) =~ s/@[^@]*$//;
  }
  elsif (setting('trust_remote_user')
    and defined $ENV{REMOTE_USER}
    and length  $ENV{REMOTE_USER}) {

      ($username = $ENV{REMOTE_USER}) =~ s/@[^@]*$//;
  }
  # this works for API calls, too
  elsif (setting('no_auth')) {
      $username = 'guest';
  }

  return unless $username;

  # from the internals of Dancer::Plugin::Auth::Extensible
  my $provider = Dancer::Plugin::Auth::Extensible::auth_provider('users');

  # may synthesize a user if validate_remote_user=false
  return $provider->get_user_details($username);
}

# send_error from inside a before hook sets the status, but its body never
# reaches the client, so an API client refused there got an empty 401 and no
# reason. halt carries the body through.
sub _api_unauthorized {
    my $error = shift;
    status 401;
    content_type 'application/json';
    return halt(to_json { error => $error, return_url => param('return_url') });
}

# /t/<tenant>/api/... before the tenant route has forwarded it, when
# request_is_api does not know it yet
sub _is_tenant_api {
    return 0 if vars->{'tenant'};
    my $tenants = uri_for('/t/')->path;
    return request->path =~ m{\A\Q$tenants\E[^/]+/api/} ? 1 : 0;
}

# Stands for the credentials of a user as they are stored now. Kept in the
# session, so that a session ends when they change. Returns undef if the
# database cannot say.
sub credential_stamp {
    my $username = shift;
    my $stamp = undef;
    try {
        my $user = schema('netdisco')->resultset('User')->find({ username => $username });
        $stamp = sha256_hex( encode_utf8( join "\0", 'user', $username, ($user
          ? (map { $user->$_ // '' } qw/password ldap radius tacacs token_auth_only/)
          : ()) ) );
    };
    return $stamp;
}

sub _session_is_current {
    return 0 unless defined session('logged_in_stamp');
    my $stamp = credential_stamp(session('logged_in_user'));
    # a short outage of the database should not log everyone out
    return 1 if not defined $stamp;
    return ((session('logged_in_stamp') || '') eq $stamp) ? 1 : 0;
}

# The user whose valid API token came with the request, if any.
sub _token_user {
    my $token = request->header('Authorization') or return undef;
    return Dancer::Plugin::Auth::Extensible::auth_provider('users')
      ->validate_api_token($token);
}

# Whether the error page may show the details that show_errors asks for: only to a
# user who has logged in.
sub may_see_error_details {
    my $allowed = 0;
    try {
        my $username = session('logged_in_user');
        $allowed = 1 if $username
          and not (setting('no_auth') and lc $username eq 'guest')
          and _session_is_current();
    };
    return $allowed;
}

# The address to log and count a login by, and whether it is certain to be the
# client's own and not that of a proxy.
my $warned_of_proxy = 0;
sub _login_address {
    my $forwarded = length(request->env->{HTTP_X_FORWARDED_FOR} || '') ? 1 : 0;
    my $address = trusted_client_address();
    return (undef, 0) unless defined $address
      and (inet_pton(AF_INET, $address) or inet_pton(AF_INET6, $address));

    warning 'X-Forwarded-For was not used for the login limit, because the request'
      . ' did not arrive from an address named in trusted_proxies; list the proxy'
      . ' there if one is in front of the web server'
      if $forwarded and not peer_is_trusted_proxy() and not $warned_of_proxy++;
    return ($address, ((peer_is_trusted_proxy() ? $forwarded : not $forwarded) ? 1 : 0));
}

sub log_login_event {
    my ($username, $event, $details) = @_;
    my ($address) = _login_address();
    my $claimed = request->remote_address;
    $details = join ' ', grep { defined and length } $details,
      (($claimed and $claimed ne ($address || '')) ? "(for $claimed)" : ());

    schema('netdisco')->resultset('UserLog')->create({
      username => _loggable($username, 50),
      userip => $address,
      event => $event,
      details => _loggable($details, 1000),
    });
}

# Counts the failed logins in the user log, for the account from one address and
# from all of them. The second does not apply to an address that the account has
# logged in from. Where clients may share the address, the first is as high as
# the second.
sub login_is_limited {
    my $username = _loggable(shift, 50);
    my $limits = setting('login_failure_limits');
    $limits = {} unless ref {} eq ref $limits;
    my $minutes = $limits->{minutes};
    return 0 unless defined $username and length $username
                    and $minutes and $minutes =~ m/^[0-9]+$/;

    my ($address, $is_certain) = _login_address();
    my $limited = 0;
    try {
        my $log = schema('netdisco')->resultset('UserLog')
          ->search({ -and => [ \[ 'lower(me.username) = lower(?)', $username ] ] });
        my $here   = { 'me.userip' => $address };
        my $logins = $log->search({ 'me.event' => { -like => 'Login (%' }, %$here });
        my $last_login = $logins->get_column('entry')->max || 0;

        my $failures = $log->search({
          'me.event'    => { -like => 'Login Failure (%' },
          'me.creation' => { '>' => \[ q{LOCALTIMESTAMP - (? * interval '1 minute')}, $minutes ] },
        });
        # a count only, as minutes above
        my ($per_address, $per_account) = map { (defined and m/^[0-9]+$/) ? $_ : 0 }
                                          @{$limits}{qw/per_address per_account/};

        my $limit_here  = ($is_certain ? $per_address : $per_account);

        $limited = 1 if $limit_here
          and $failures->search({ %$here, 'me.entry' => { '>' => $last_login } })->count >= $limit_here;
        $limited = 1 if $per_account and not $last_login
          and $failures->count >= $per_account;
    }
    catch { error "cannot count failed logins: $_" };

    warning sprintf 'login refused for "%s" from %s: too many failures in %s minutes',
      $username, ($address || 'an unknown address'), $minutes if $limited;
    return $limited;
}

# Dancer will create a session if it sees its own cookie. For the API and also
# various auto login options we need to bootstrap the session instead. If no
# auth data passed, then the hook simply returns, no session is set, and the
# user is redirected to login page.
hook 'before' => sub {
    my $theme_by_name = qr{\A\Q@{[ uri_for('/theme/')->path ]}\E[A-Za-z0-9_-]+\.css\z};

    # return if request is for endpoints not requiring a session
    return if (
      request->path eq uri_for('/login')->path
      or request->path eq uri_for('/logout')->path
      or request->path eq uri_for('/swagger.json')->path
      or request->path eq uri_for('/theme.css')->path
      or request->path =~ $theme_by_name
      or index(request->path, uri_for('/swagger-ui')->path) == 0
      or (setting('health_path')  and request->path eq uri_for(setting('health_path'))->path)
      or (setting('metrics_path') and request->path eq uri_for(setting('metrics_path'))->path)
    );

    # Dancer will issue a cookie to the client which could be returned and
    # cause API calls to succeed without passing token. Kill the session.
    # (the token was checked already if this is a forward of an API request)
    return if vars->{'api_token_login'};
    my $is_api = (request_is_api or _is_tenant_api());
    session->destroy if $is_api;

    # ...otherwise, we can short circuit if Dancer reads its cookie OK
    # unless the password was changed, or the user deleted, since it was made
    if (session('logged_in_user')) {
        return if _session_is_current();
        session->destroy;
    }

    my $delegated = _get_delegated_authn_user();

    # this ordering allows override of delegated authN if given creds

    # protect against delegated authN config but no valid user
    if ((not $delegated) and
      (setting('trust_x_remote_user') or setting('trust_remote_user'))) {
        session->destroy;
        request->path_info('/');
    }
    # API calls must conform strictly to path and header requirements
    elsif ($is_api and request->header('Authorization')) {
        # a token is checked before the tenant route forwards
        return _api_unauthorized('not authorized') if vars->{'tenant'};

        # from the internals of Dancer::Plugin::Auth::Extensible
        my $provider = Dancer::Plugin::Auth::Extensible::auth_provider('users');

        my $token = request->header('Authorization');
        my $user = $provider->validate_api_token($token)
          or return _api_unauthorized('invalid or expired token');

        session(logged_in_user => $user->username);
        session(logged_in_user_realm => 'users');
        # Web.pm sends no session cookie then. A var, because it outlasts the
        # forward to an /ajax/ route, which does not look like an API request.
        var(api_token_login => 1);
    }
    elsif ($delegated) {
        session(logged_in_user => $delegated->username);
        session(logged_in_stamp => credential_stamp($delegated->username));
        session(logged_in_user_realm => 'users');
    }
    else {
        # An API request with no credentials is answered here. The handler for
        # '/' tells the API apart by the Accept header alone, so a client that
        # sent none got the login page as HTML, with a 200 and a JSON
        # Content-Type, and took that for success.
        return _api_unauthorized('not authorized') if $is_api;

        # user has no AuthN - force to handler for '/'
        request->path_info('/');
    }
};

# override default login_handler so we can log access in the database
swagger_path {
  description => 'Obtain an API Key',
  tags => ['General'],
  path => (setting('url_base') ? setting('url_base')->with('/login')->path : '/login'),
  parameters => [],
  responses => { default => { examples => {
    'application/json' => { api_key => 'cc9d5c02d8898e5728b7d7a0339c0785' } } },
  },
},
post '/login' => sub {
    my $api = ((request->accept and request->accept =~ m/(?:json|javascript)/) ? true : false);

    # from the internals of Dancer::Plugin::Auth::Extensible
    my $provider = Dancer::Plugin::Auth::Extensible::auth_provider('users');

    # get authN data from BasicAuth header used by API, put into params
    my $authheader = request->header('Authorization');
    if (defined $authheader and $authheader =~ /^Basic (.*)$/i) {
        my ($u, $p) = split(m/:/, (MIME::Base64::decode($1) || ":"));
        params->{username} = $u;
        params->{password} = $p;
    }

    # validate authN
    my $limited = login_is_limited(param('username'));
    my ($success, $realm) = $limited ? ()
      : authenticate_user(param('username'),param('password'));

    # one refused by the limit is not counted, or the limit would not end
    log_login_event(param('username'), (sprintf 'Login Failure (%s)', ($api ? 'API' : 'WebUI')),
      param('return_url'))
      if not $success and not $limited
         and defined param('username') and length param('username');

    # or try to get user from somewhere else
    my $delegated = _get_delegated_authn_user();

    if (($success and not
          # protect against delegated authN config but no valid user (then must ignore params)
          (not $delegated and (setting('trust_x_remote_user') or setting('trust_remote_user'))))
        or $delegated) {

        # this ordering allows override of delegated user if given creds
        my $user = ($success ? $provider->get_user_details(param('username'))
                             : $delegated);

        session logged_in_user => $user->username;
        session logged_in_stamp => credential_stamp($user->username);
        session logged_in_fullname => ($user->fullname || '');
        session logged_in_user_realm => ($realm || 'users');

        log_login_event(session('logged_in_user'),
          (sprintf 'Login (%s)', ($api ? 'API' : 'WebUI')), param('return_url'));
        $user->update({ last_on => \'LOCALTIMESTAMP' });

        if ($api) {
            header('Content-Type' => 'application/json');

            my $body = try { from_json(request->body) } catch { {} };
            my $want_permanent = $body->{permanent} && setting('allow_permanent_tokens');
            my $token_acl      = $body->{token_acl};

            # refused, so that a token never lacks the restriction asked for
            if ($token_acl and ref $token_acl) {
                status(400);
                return to_json { error => 'token_acl must be a string naming a Host Group ACL' };
            }

            $user->update({
              token_from      => time,
              token_no_expire => ($want_permanent ? \"true" : \"false"),
              ($token_acl ? (token_acl => $token_acl) : ()),
              ($provider->validate_api_token($user->token)
                ? () : (token => random_token())),
            })->discard_changes();

            return to_json {
              api_key   => $user->token,
              permanent => ($user->token_no_expire ? \1 : \0),
              ($user->token_acl
                ? (token_acl => $user->token_acl) : ()),
            };
        }

        redirect safe_return_url(param('return_url'));
    }
    else {
        # invalidate session cookie
        session->destroy;

        if ($api) {
            header('Content-Type' => 'application/json');
            status($limited ? 429 : 'unauthorized');
            return to_json { error => ($limited
              ? 'too many failed logins, try again later' : 'authentication failed') };
        }

        vars->{login_failed}++;
        forward uri_for('/login'),
          { login_failed => 1, login_limited => $limited, return_url => param('return_url') },
          { method => 'GET' };
    }
};

# ugh, *puke*, but D::P::Swagger has no way to set this with swagger_path
# must be after the path is declared, above.
Dancer::Plugin::Swagger->instance->doc
  ->{paths}->{ (setting('url_base') ? setting('url_base')->with('/login')->path : '/login') }
  ->{post}->{security}->[0]->{BasicAuth} = [];

# we override the default login_handler, so logout has to be handled as well
swagger_path {
  description => 'Destroy user API Key and session cookie',
  tags => ['General'],
  path => (setting('url_base') ? setting('url_base')->with('/logout')->path : '/logout'),
  parameters => [],
  responses => { default => { examples => { 'application/json' => {} } } },
},
get '/logout' => sub {
    my $api = ((request->accept and request->accept =~ m/(?:json|javascript)/) ? true : false);

    # a GET, which the check for every other request leaves alone
    _refuse_cross_site($api);

    # the before hook skips this path, so a token alone has made no session
    my $session_is_current = _session_is_current();
    my $token_user = ($session_is_current ? undef : _token_user());

    # clear out API token
    my $user = $token_user || schema('netdisco')->resultset('User')
      ->find({ username => session('logged_in_user')});
    $user->update({token => undef, token_from => undef})->discard_changes()
      if $user and $user->in_storage and ($token_user or $session_is_current);

    # invalidate session cookie
    # (a cookie kept from before a password change names nobody to log out)
    my $username = ($token_user ? $token_user->username
      : $session_is_current ? session('logged_in_user') : undef);
    session->destroy;

    log_login_event($username, (sprintf 'Logout (%s)', ($api ? 'API' : 'WebUI')))
      if defined $username;

    if ($api) {
        header('Content-Type' => 'application/json');
        return to_json {};
    }

    redirect uri_for(setting('web_home'))->path;
};

# require_role answers a valid token that lacks the role with a 302 to the
# denied page. An API client cannot tell that from a broken token or a moved
# endpoint, and one that follows it gets an answer from a page it never asked
# for while the request it made did nothing. The token was fine and the role
# was missing, which is what 403 means, so answer that before the plugin
# redirects. An invalid token is still 401, from the before hook above.
hook permission_denied => sub {
    send_error('insufficient role for this endpoint', 403) if request_is_api;
};

# user redirected here when require_role does not succeed
any qr{^/(?:login(?:/denied)?)?} => sub {
    my $api = ((request->accept and request->accept =~ m/(?:json|javascript)/) ? true : false);

    # A user who is signed in gets the home page here, which looks like a
    # broken link unless it says that the role is what was missing.
    my $denied = (session('logged_in_user')
      and request->path_info eq '/login/denied');

    if ($api) {
      header('Content-Type' => 'application/json');
      status('unauthorized');
      return to_json {
        error => 'not authorized',
        return_url => param('return_url'),
      };
    }
    elsif (request->header('HX-Request')) {
      # htmx sends HX-Request and not X-Requested-With, so without this branch
      # an expired session answers a pane with the whole login page and 200,
      # and htmx swaps that into the pane. HX-Redirect takes the browser to
      # the login page instead.
      #
      # The return_url the before hook computed is the pane's own path, which
      # is a fragment and not somewhere to send a reader after login. htmx
      # carries the address bar in HX-Current-URL, which is where they were.
      my $back = request->header('HX-Current-URL') || param('return_url');
      header('HX-Redirect' =>
        uri_for(($denied ? '/login/denied' : '/login'), { return_url => $back })->path_query);
      status('unauthorized');
      return '';
    }
    elsif (defined request->header('X-Requested-With')
           and request->header('X-Requested-With') eq 'XMLHttpRequest') {
      status('unauthorized');
      return '<div class="col-md-2 alert alert-danger"><i class="fas fa-ban"></i> Error: unauthorized.</div>';
    }
    else {
      var('denied' => true) if $denied;
      template 'index', {
        return_url => param('return_url')
      }, { layout => 'main' };
    }
};

true;
