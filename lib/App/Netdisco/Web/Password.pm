package App::Netdisco::Web::Password;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;
use Dancer::Plugin::Passphrase;

use Digest::MD5 ();
use App::Netdisco::Util::Web 'password_octets';

sub _make_password {
  my $pass = password_octets(shift || passphrase->generate_random);
  if (setting('safe_password_store')) {
      return passphrase($pass)->generate;
  }
  else {
      return Digest::MD5::md5_hex($pass),
  }
}

sub _bail {
    var('passchange_failed' => 1);
    return template 'password.tt', {}, { layout => 'main' };
}

any ['get', 'post'] => '/password' => require_login sub {
    my $old = param('old');
    my $new = param('new');
    my $confirm = param('confirm');

    if (request->is_post) {
        unless ($old and $new and $confirm and ($new eq $confirm)) {
            return _bail();
        }

        # counted like a login
        return _bail()
          if App::Netdisco::Web::AuthN::login_is_limited( session('logged_in_user') );

        my ($success, $realm) = authenticate_user(
            session('logged_in_user'), $old
        );
        if (not $success) {
            App::Netdisco::Web::AuthN::log_login_event(
              session('logged_in_user'), 'Login Failure (Password)' );
            return _bail();
        }

        my $user = schema('netdisco')->resultset('User')
          ->find({username => session('logged_in_user')});
        return _bail() if not $user;

        # new credentials end the token, see credential_stamp
        $user->update({
          password => _make_password($new),
          token => undef, token_from => undef, token_no_expire => \'false',
        });
        session(logged_in_stamp =>
          App::Netdisco::Web::AuthN::credential_stamp( session('logged_in_user') ));
        var('passchange_ok' => 1);
    }

    template 'password.tt', {}, { layout => 'main' };
};

true;
