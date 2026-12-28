package App::Netdisco::Web::Auth::Provider::DBIC;

use strict;
use warnings;

use base 'Dancer::Plugin::Auth::Extensible::Provider::Base';

# with thanks to yanick's patch at
# https://github.com/bigpresh/Dancer-Plugin-Auth-Extensible/pull/24

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Passphrase;
use Digest::MD5;
use Net::LDAP;
use Authen::Radius;
use Path::Class;
use File::ShareDir 'dist_dir';
use Try::Tiny;
use NetAddr::IP::Lite ':lower';

use App::Netdisco::Util::Permission 'check_acl';
use App::Netdisco::Util::Web
  qw/password_octets trusted_client_address warn_forwarded_address_ignored
     tacacs_configured tacacs_unavailable/;

sub authenticate_user {
    my ($self, $username, $password) = @_;
    return unless defined $username;

    my $user = $self->get_user_details($username);
    if (not $user or not $user->in_storage) {
        _spend_password_check($password);
        return;
    }
    return $self->match_password($password, $user);
}

# the same work as for a password that is checked
my $unused_hash;
sub _spend_password_check {
    my $password = password_octets(shift) or return;
    try {
        $unused_hash ||= passphrase('unused')->generate;
        passphrase($password)->matches($unused_hash);
    };
    return;
}

sub get_user_details {
    my ($self, $username) = @_;
    # a name is text
    return undef if ref $username;

    my $settings = $self->realm_settings;
    my $database = schema($settings->{schema_name})
        or die "No database connection";

    my $users_table     = $settings->{users_resultset}       || 'User';
    my $username_column = $settings->{users_username_column} || 'username';

    # case insensitive match on username, no wildcards
    (my $pattern = $username) =~ s/([\\%_])/\\$1/g;

    my $user = try {
      # not a valid name
      return if $username =~ m/\0/;

      my @found = $database->resultset($users_table)->search({
          $username_column => { -ilike => $pattern },
      })->all;

      # names may differ by case alone, and then only an exact match counts
      my ($exact) = grep { $_->get_column($username_column) eq $username } @found;
      $exact || (1 == scalar @found ? $found[0] : undef);
    };

    # each of these settings permits no user in the database
    # so create a pseudo user entry instead
    if (not $user and
        (setting('no_auth') or
          (not setting('validate_remote_user')
           and (setting('trust_remote_user') or setting('trust_x_remote_user')) ))) {

        $user = $database->resultset($users_table)
          ->new_result({username => $username});
    }

    return $user;
}

sub validate_api_token {
    my ($self, $token) = @_;
    return unless defined $token;

    my $settings = $self->realm_settings;
    my $database = schema($settings->{schema_name})
        or die "No database connection";

    my $users_table  = $settings->{users_resultset}    || 'User';
    my $token_column = $settings->{users_token_column} || 'token';

    $token =~ s/^(?:Apikey|Bearer) //i; # swagger-ui omits scheme; also accept Bearer
    my $user = try {
      $database->resultset($users_table)->find({ $token_column => $token },
        { prefetch => { token_acl_name => { mappings => [qw/left_acl right_acl/] } } });
    };

    return undef unless $user and $user->in_storage and $user->token_from
      and ($user->token_no_expire
        or $user->token_from > (time - setting('api_token_lifetime')));

    # the ACL is loaded when the user is loaded from the DB above
    if ($user->token_acl) {
        # NetAddr::IP::Lite->new(undef) is a truthy 0.0.0.0/0 in every stable
        # release, which a negated list matches, so refuse an absent address here.
        my $address = trusted_client_address();
        my $client = ($address ? NetAddr::IP::Lite->new($address) : undef);
        if (not $client
            or not _token_acl_matches($client, $user->token_acl_name)) {
            warn_forwarded_address_ignored('an API token access list');
            return undef;
        }
    }

    return $user;
}

# Matches the rows fetched with the user, not host_groups[acl name]. Tokens
# always belong to the default database, while host_groups holds the current
# tenant's named ACLs, so under /t/<tenant>/ a tenant ACL of the same name
# must not decide whether a token is accepted. No rows fails closed, as
# check_acl on an empty list would not.
sub _token_acl_matches {
    my ($client, $acl) = @_;
    return 0 unless $acl;
    foreach my $map ($acl->mappings->all) {
        return 1 if check_acl($client, $map->left_acl->rules);
    }
    return 0;
}

sub get_user_roles {
    my ($self, $username) = @_;
    return unless defined $username;

    my $settings = $self->realm_settings;
    my $database = schema($settings->{schema_name})
        or die "No database connection";

    # Get details of the user first; both to check they exist, and so we have
    # their ID to use.
    my $user = $self->get_user_details($username)
        or return;

    my $roles       = $settings->{roles_relationship} || 'roles';
    my $role_column = $settings->{role_column}        || 'role';

    # this method returns a list of current user roles
    # but for API with trust_remote_user, trust_x_remote_user, and no_auth
    # we need to fake that there is a valid API key

    my $api_requires_key =
      (setting('trust_remote_user') or setting('trust_x_remote_user') or setting('no_auth'))
        eq '1' ? 'false' : 'true';

    return [ try {
      $user->$roles->search({}, { bind => [
          $api_requires_key, setting('api_token_lifetime'),
          $api_requires_key, setting('api_token_lifetime'),
        ] })->get_column( $role_column )->all;
    } ];
}

sub match_password {
    my($self, $password, $user) = @_;
    return unless $user;

    my $settings = $self->realm_settings;
    my $username_column = $settings->{users_username_column} || 'username';

    my $pwmatch_result = 0;
    my $username = $user->$username_column;

    if ($user->ldap) {
      $pwmatch_result = $self->match_with_ldap($password, $username);
    }
    elsif ($user->radius) {
      $pwmatch_result = $self->match_with_radius($password, $username);
    }
    elsif ($user->tacacs) {
      $pwmatch_result = $self->match_with_tacacs($password, $username);
    }
    else {
      $pwmatch_result = $self->match_with_local_pass($password, $user);
    }

    return $pwmatch_result;
}

sub match_with_local_pass {
    my($self, $password, $user) = @_;

    my $settings = $self->realm_settings;
    my $password_column = $settings->{users_password_column} || 'password';

    return unless $password;
    if (not $user->$password_column) {
        _spend_password_check($password);
        return;
    }
    $password = password_octets($password);

    if ($user->$password_column !~ m/^{[A-Z]+}/) {
        my $sum = Digest::MD5::md5_hex($password);

        if ($sum eq $user->$password_column) {
            if (setting('safe_password_store')) {
                # upgrade password if successful, and permitted
                $user->update({password => passphrase($password)->generate});
            }
            return 1;
        }
        else {
            _spend_password_check($password);
            return 0;
        }
    }
    else {
        if (not passphrase($password)->matches($user->$password_column)) {
            # the same work for every hash
            _spend_password_check($password) if password_hash_is_stale($user->$password_column);
            return 0;
        }

        # a hash carries the work factor it was made with, so a raised setting
        # reaches an existing password only by rewriting it on a good login
        if (setting('safe_password_store')
            and password_hash_is_stale($user->$password_column)) {
            $user->update({password => passphrase($password)->generate});
        }
        return 1;
    }
}

# True only when the stored hash is bcrypt, the configured work factor is
# readable, and the hash was made with a lower one. Anything else is left
# alone: an unrecognised scheme is not ours to rewrite.
sub password_hash_is_stale {
    my $hash = shift;
    return 0 unless defined $hash;

    my ($stored) = $hash =~ m/^\{CRYPT\}\$2a\$(\d\d)\$/;
    return 0 unless defined $stored;

    my $wanted = ((setting('plugins') || {})->{'Passphrase'} || {})
                   ->{'Bcrypt'}->{'cost'};
    return 0 unless defined $wanted and $wanted =~ m/^\d+$/;

    return (($stored + 0) < ($wanted + 0)) ? 1 : 0;
}

sub match_with_ldap {
    my($self, $pass, $user) = @_;

    return unless setting('ldap') and ref {} eq ref setting('ldap');
    my $conf = setting('ldap');

    my $ldapuser = $conf->{user_string};
    $ldapuser =~ s/\%USER\%?/$user/egi;

    # If we can bind as anonymous or proxy user,
    # search for user's distinguished name
    if ($conf->{proxy_user}) {
        my $user   = $conf->{proxy_user};
        my $pass   = $conf->{proxy_pass};
        my $attrs  = ['distinguishedName'];
        my $result = _ldap_search($ldapuser, $attrs, $user, $pass);
        $ldapuser  = $result->[0] if ($result->[0]);
    }
    # otherwise, if we can't search and aren't using AD and then construct DN
    # by appending base
    elsif ($ldapuser =~ m/=/) {
        $ldapuser = "$ldapuser,$conf->{base}";
    }

    foreach my $server (@{$conf->{servers}}) {
        my $ldap = _ldap_session($conf, $server) or next;
        my $msg  = $ldap->bind($ldapuser, password => $pass);
        $ldap->unbind(); # take down session

        return 1 unless $msg->code();
        _log_ldap_bind_failure($conf, $server, $msg, '');
    }

    return undef;
}

sub _ldap_session {
    my ($conf, $server) = @_;
    my ($ldap, $refusal);
    my %opts = _ldap_options($conf, $server, 'opts');
    try {
        $ldap = Net::LDAP->new($server, %opts);
        $refusal = ($@ || 'unknown reason') unless $ldap;
    }
    catch { $refusal = _without_perl_line($_) };
    if (not $ldap) {
        error sprintf 'LDAP connection to %s failed, server skipped: %s',
          $server, _ldap_reason($conf, $server, $refusal, 'opts', \%opts);
        return;
    }
    return $ldap unless $conf->{tls_opts};
    return $ldap if $ldap->socket->isa('IO::Socket::SSL');

    my %tls_opts = _ldap_options($conf, $server, 'tls_opts', $opts{verify});
    my $msg = try { $ldap->start_tls(%tls_opts) } catch {
        my $reason = _without_perl_line($_);
        error sprintf 'LDAP StartTLS with %s could not start, server skipped: %s'
          . ' (check tls_opts in the ldap setting)', $server, $reason;
        undef;
    };
    return $ldap if $msg and not $msg->code();

    error sprintf 'LDAP StartTLS with %s failed, server skipped: %s',
      $server, _ldap_reason($conf, $server, $msg->error(), 'tls_opts', \%tls_opts) if $msg;
    $ldap->disconnect();
    return;
}

# the options under $key in the ldap setting. Net::LDAP takes any verify that it
# does not know as none
sub _ldap_options {
    my ($conf, $server, $key, $default) = @_;
    my %options = (ref {} eq ref $conf->{$key} ? %{ $conf->{$key} } : ());

    my $verify = $options{verify} // $default // 'require';
    if ($verify !~ m/\A(?:none|optional|require)\z/i) {
        error sprintf '"verify: %s" under %s in the ldap setting is taken as require.'
          . ' It can be none, optional or require.', $verify, $key;
        $verify = 'require';
    }
    $options{verify} = $verify;

    # a certificate has an IPv6 address without the brackets
    $options{sslserver} //= $1 if $server =~ m/\[([^\]]+)\]/;
    return %options;
}

sub _without_perl_line {
    (my $reason = shift) =~ s/ at \S+ line \d+\.?\s*\z//;
    return $reason;
}

# the reason, and when the server's certificate failed the check, what to set.
# $key is where the options of this path are: opts for ldaps://, tls_opts for
# StartTLS
sub _ldap_reason {
    my ($conf, $server, $reason, $key, $options) = @_;
    return $reason
      unless $reason =~ m/(certificate verify|hostname verification) failed/;
    my $is_name = ($1 eq 'hostname verification');

    my $from = (($key eq 'tls_opts' and defined $conf->{tls_opts}{verify}) ? 'tls_opts' : 'opts');
    my ($host) = _ldap_host_and_port($server);
    my $name = $options->{sslserver} // $host;

    return qq{$reason. }
      . ($is_name
          ? qq{The server's certificate is not for "$name". Use a name from the certificate in "servers",}
            . qq{ or set "sslserver" under $key to one, which then applies to every server.}
          : qq{If the certificate has not expired, set "cafile: /path/to/ca.pem" under $key to the CA that signed it,}
            . ' or add that CA to the system CA store.')
      . qq{ To turn the check off, set "verify: none" under $from in the ldap setting.};
}

sub _ldap_host_and_port {
    (my $host = shift) =~ s{^\w+://|/.*}{}g;
    my $port = ($host =~ s/^([^:]+|\[.*\]):(\d+)$/$1/ ? $2 : 389);
    return ($host, $port);
}

# a wrong password (49) is not worth an error. with TLS 1.3 a server that
# rejects the client certificate says so here, and not at StartTLS
sub _log_ldap_bind_failure {
    my ($conf, $server, $msg, $kind) = @_;
    return if not $msg->code() or $msg->code() == 49;

    my $hint = '';
    my $cert = ($conf->{tls_opts} || {})->{clientcert};
    my $is_ldaps = ($server =~ m{^ldaps://}i or lc(($conf->{opts} || {})->{scheme} || '') eq 'ldaps');
    # 1, 81 and 82: the connection ended, and not an answer to the bind
    if ($cert and not $is_ldaps and grep { $msg->code() == $_ } 1, 81, 82) {
        $hint = sprintf '. The ldap setting has "clientcert" under tls_opts: the server may have rejected'
          . ' that certificate (with TLS 1.3 this shows up at the bind, not at StartTLS). Check with:'
          . ' openssl s_client -connect %s:%s -starttls ldap -cert %s -key %s',
          _ldap_host_and_port($server), $cert, ($conf->{tls_opts}{clientkey} || '');
    }
    error sprintf 'LDAP %sbind with %s failed: %s (%s)%s',
      $kind, $server, $msg->error(), $msg->error_name(), $hint;
}

sub _ldap_search {
    my ($filter, $attrs, $user, $pass) = @_;
    my $conf = setting('ldap');

    return undef unless defined($filter);
    return undef if (defined $attrs and ref [] ne ref $attrs);

    foreach my $server (@{$conf->{servers}}) {
        my $ldap = _ldap_session($conf, $server) or next;
        my $msg  = undef;

        if ( $user and $user ne 'anonymous' ) {
            $msg = $ldap->bind($user, password => $pass);
        }
        else {
            $msg = $ldap->bind();
        }
        _log_ldap_bind_failure($conf, $server, $msg,
          (($user and $user ne 'anonymous') ? 'proxy ' : 'anonymous '));

        $msg = $ldap->search(
          base   => $conf->{base},
          filter => "($filter)",
          attrs  => $attrs,
        );

        $ldap->unbind(); # take down session

        my $entries = [$msg->entries];
        return $entries unless $msg->code();
    }

    return undef;
}

my $MESSAGE_AUTHENTICATOR = 80;
my $WARNED_MESSAGE_AUTHENTICATOR = 0;

sub match_with_radius {
  my($self, $pass, $user) = @_;
  my $conf = setting('radius');
  return unless ref {} eq ref $conf and $conf->{'server'};

  my $servers = (ref [] eq ref $conf->{'server'}
    ? $conf->{'server'} : [$conf->{'server'}]);
  return unless scalar @$servers;
  my $radius = Authen::Radius->new(
    NodeList => $servers,
    Secret   => $conf->{'secret'},
    TimeOut  => $conf->{'timeout'} || 15,
    Rfc3579MessageAuth => 1,
  );
  my $dict_dir = Path::Class::Dir->new( dist_dir('App-Netdisco') )
    ->subdir('contrib')->subdir('raddb')->file('dictionary')->stringify;
  Authen::Radius->load_dictionary($dict_dir);

  $radius->add_attributes(
     { Name => 'User-Name',         Value => $user },
     { Name => 'User-Password',     Value => password_octets($pass) }
  );

  if ($conf->{'vsa'}) {
    foreach my $vsa (@{$conf->{'vsa'}}) {
      $radius->add_attributes(
        {
          Name   => $vsa->{'name'},
          Value  => $vsa->{'value'},
          Type   => $vsa->{'type'},
          Vendor => $vsa->{'vendor'},
          Tag    => $vsa->{'tag'}
        },
      );
    }
  }


  $radius->send_packet(ACCESS_REQUEST);

  my $type = $radius->recv_packet();
  return 0 unless defined $type and $type eq ACCESS_ACCEPT;

  # recv_packet() checks this attribute when the reply has it (RFC 3579)
  if (not grep { $_->{Code} == $MESSAGE_AUTHENTICATOR } $radius->get_attributes) {
    if ($conf->{'require_message_authenticator'} // 1) {
      error sprintf 'RADIUS login for %s refused: the reply has no Message-Authenticator.'
        .' Update the RADIUS server to send one, or set'
        .' require_message_authenticator: false under radius to accept such replies.', $user;
      return 0;
    }
    warning 'The RADIUS server sends no Message-Authenticator in its replies.'
      .' Update it, then remove require_message_authenticator: false from the'
      .' radius setting.'
      unless $WARNED_MESSAGE_AUTHENTICATOR++;
  }

  return 1;
}

sub match_with_tacacs {
  my($self, $pass, $user) = @_;
  return unless tacacs_configured();

  if (my $advice = tacacs_unavailable()) {
      error sprintf 'TACACS+ login for %s refused: %s', $user, $advice;
      return undef;
  }

  my $conf = setting('tacacs');
  my $tacacs = new Authen::TacacsPlus(@$conf);
  if (not $tacacs) {
      debug sprintf('auth error: Authen::TacacsPlus: %s', Authen::TacacsPlus::errmsg());
      return undef;
  }

  my $tacacs_return = $tacacs->authen($user,$pass);
  if (not $tacacs_return) {
      debug sprintf('error: Authen::TacacsPlus: %s', Authen::TacacsPlus::errmsg());
  }
  $tacacs->close();

  return $tacacs_return;
}

1;
