package App::Netdisco::Web::Plugin::AdminTask::Users;

use Dancer ':syntax';
use Dancer::Plugin::Ajax;
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;
use Dancer::Plugin::Passphrase;

use App::Netdisco::Web::Plugin;
use App::Netdisco::Util::Token 'random_token';
use App::Netdisco::Util::Web 'password_octets';
use List::MoreUtils 'uniq';
use Digest::MD5 ();

register_admin_task({
  tag => 'users',
  label => 'User Management',
  provides_csv => 1,
});

sub _sanity_ok {
    return 0 unless param('username')
      and param('username') =~ m/^[[:print:] ]+$/;
    return 1;
}

sub _make_password {
  my $pass = password_octets(shift || passphrase->generate_random);
  if (setting('safe_password_store')) {
      return passphrase($pass)->generate;
  }
  else {
      return Digest::MD5::md5_hex($pass),
  }
}

sub _port_control_fields {
  my $mode = param('port_control') || '';
  return (port_control => \'false', portctl_roles => undef) unless $mode;
  return (port_control => \'true',  portctl_roles => undef) if $mode eq '_global_';

  send_error('Bad Request', 400) unless $mode eq '_roles_';

  my $given = param('portctl_roles');
  my @roles = uniq grep { defined and length }
    (ref $given eq ref [] ? @$given : ($given));
  send_error('Bad Request', 400) unless scalar @roles;

  return (port_control => \'true', portctl_roles => \@roles);
}

ajax '/ajax/control/admin/users/add' => require_role setting('defanged_admin') => sub {
    send_error('Bad Request', 400) unless _sanity_ok();
    my %port_control = _port_control_fields();

    schema('netdisco')->txn_do(sub {
      schema('netdisco')->resultset('User')
        ->create({
          username => param('username'),
          fullname => param('fullname'),

          (param('auth_method') eq 'permanent_token' ? (
            password => undef,
            ldap => \'false', radius => \'false', tacacs => \'false',
            token_auth_only  => \'true',
            token_no_expire  => \"true",
            token_acl        => (param('token_acl') || undef),
          ) : (
            password => _make_password(param('password')),
            token_auth_only => \'false',
            token_no_expire => \"false",
            token_acl       => undef,
            (param('auth_method') ? (
              (ldap => (param('auth_method') eq 'ldap' ? \'true' : \'false')),
              (radius => (param('auth_method') eq 'radius' ? \'true' : \'false')),
              (tacacs => (param('auth_method') eq 'tacacs' ? \'true' : \'false')),
            ) : (
              ldap => \'false',
              radius => \'false',
              tacacs => \'false',
            )),
          )),

          %port_control,

          admin => (param('admin') ? \'true' : \'false'),
          note => param('note'),
        });
    });

    return '';
};

ajax '/ajax/control/admin/users/del' => require_role setting('defanged_admin') => sub {
    send_error('Bad Request', 400) unless _sanity_ok();

    schema('netdisco')->txn_do(sub {
      schema('netdisco')->resultset('User')
        ->find({username => param('username')})->delete;
    });

    return '';
};

ajax '/ajax/control/admin/users/update' => require_role setting('defanged_admin') => sub {
    send_error('Bad Request', 400) unless _sanity_ok();
    my %port_control = _port_control_fields();

    schema('netdisco')->txn_do(sub {
      my $user = schema('netdisco')->resultset('User')
        ->find({username => param('username')});
      return unless $user;

      # new credentials end a token as they do the sessions, see credential_stamp
      my $method = param('auth_method') || '';
      my $new_password = (param('password') and param('password') ne '********');
      my $new_method = ($user->token_auth_only
        or scalar grep { ($user->$_ ? 1 : 0) != ($method eq $_ ? 1 : 0) } qw/ldap radius tacacs/);

      $user->update({
        fullname => param('fullname'),

        ((param('auth_method') eq 'permanent_token') ? (
          password => undef,
          ldap => \'false', radius => \'false', tacacs => \'false',
          token_auth_only  => \'true',
          token_no_expire  => (param('auth_method') eq 'permanent_token' ? \"true" : \"false"),
          # kept when the form has no such field
          (defined param('token_acl')
            ? (token_acl => (param('token_acl') || undef)) : ()),
          # a permanent token is always a new one
          ($user->token_auth_only ? () : (token => undef, token_from => undef)),
        ) : (
          token_auth_only => \'false',
          token_no_expire => \"false",
          (($new_password or $new_method)
            ? (token => undef, token_from => undef) : ()),
          # the ACL stays for the next token, and changes when the form sends
          # the field
          (defined param('token_acl')
            ? (token_acl => (param('token_acl') || undef)) : ()),
          ($new_password
            ? (password => _make_password(param('password')))
            : ()),
          (param('auth_method') ? (
            (ldap => (param('auth_method') eq 'ldap' ? \'true' : \'false')),
            (radius => (param('auth_method') eq 'radius' ? \'true' : \'false')),
            (tacacs => (param('auth_method') eq 'tacacs' ? \'true' : \'false')),
          ) : (
            ldap => \'false',
            radius => \'false',
            tacacs => \'false',
          )),
        )),

        %port_control,

        admin => (param('admin') ? \'true' : \'false'),
        note => param('note'),
      });
    });

    # the session of an admin who changed their own password goes on
    session(logged_in_stamp =>
      App::Netdisco::Web::AuthN::credential_stamp( session('logged_in_user') ))
      if (session('logged_in_user') || '') eq param('username');

    return '';
};

ajax '/ajax/control/admin/users/token' => require_role setting('defanged_admin') => sub {
  send_error('Bad Request', 400) unless _sanity_ok();

  my $user = schema('netdisco')->resultset('User')
    ->find({ username => param('username') });
  send_error('Not Found', 404) unless $user and $user->in_storage;

  my $token;
  schema('netdisco')->txn_do(sub {
    $user->update({ token => random_token(), token_from => time });
    $user->discard_changes();
    $token = $user->token;
  });

  header('Content-Type' => 'text/plain');
  return $token;
};

get '/ajax/content/admin/users' => require_role admin => sub {
    my @results = schema('netdisco')->resultset('User')
      ->search(undef, {
        '+columns' => {
          created    => \"to_char(creation, 'YYYY-MM-DD HH24:MI')",
          last_seen  => \"to_char(last_on,  'YYYY-MM-DD HH24:MI')",
          token_hint => \"right(token, 8)",
        },
        order_by => [qw/fullname username/]
      })->hri->all;

    return unless scalar @results;

    my @port_control_roles = keys %{ setting('portctl_by_role') || {} };

    my @host_group_acls =
      schema(vars->{'tenant'})->resultset('AccessControlListName')->host_acl_names;

    if ( request->is_ajax ) {
        template 'ajax/admintask/users.tt',
            { results => \@results,
              host_group_acls => [ uniq sort {$a cmp $b} @host_group_acls ],
              port_control_roles => [ uniq sort {$a cmp $b} @port_control_roles ],
            },
            { layout  => undef };
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/admintask/users_csv.tt',
            { results => \@results, },
            { layout  => undef };
    }
};

true;
