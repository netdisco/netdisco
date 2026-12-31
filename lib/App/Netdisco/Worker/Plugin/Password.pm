package App::Netdisco::Worker::Plugin::Password;

use Dancer ':syntax';
use Dancer::Plugin::DBIC 'schema';
use Dancer::Plugin::Passphrase;

use App::Netdisco::Util::Token 'random_token';
use App::Netdisco::Worker::Plugin;
use aliased 'App::Netdisco::Worker::Status';

use Digest::MD5 ();

register_worker({ phase => 'check' }, sub {
  my ($job, $workerconf) = @_;
  my $refusal = why_refused($job)
    or return Status->done('Password is able to run');

  # --quiet hides the status line
  print STDERR "$refusal\n" if $ENV{ND2_DO_QUIET};
  return Status->error($refusal);
});

register_worker({ phase => 'main' }, sub {
  my ($job, $workerconf) = @_;
  my $username = $job->extra;
  my $create = (($job->port || '') eq 'admin');

  my $user = find_user($username);

  if (my $refusal = why_not_this_user($user, $create)) {
      $refusal = sprintf $refusal, $username;
      # --quiet hides the status line
      print STDERR "$refusal\n" if $ENV{ND2_DO_QUIET};
      return Status->error($refusal);
  }

  my $created = ($user->in_storage ? false : true);
  $username = $user->username;
  my $password = set_random_password($user);

  # --quiet hides the status line below
  print "$password\n" if $ENV{ND2_DO_QUIET};

  return Status->done(sprintf '%s %s: %s',
    ($created ? 'Created admin user' : 'Set a new password for user'),
    $username, $password);
});

sub why_refused {
  my $job = shift;
  return 'Missing user (-e).' unless $job->extra;

  # a queued job keeps its result in the job log
  return 'Run password with netdisco-do, so that the new password is shown'
    .' only to you.' if $job->job;
  return undef;
}

# logins ignore the case of a name, so a name that differs only in case is
# the same user
sub find_user {
  my $username = shift;
  my $users = schema('netdisco')->resultset('User');

  return $users->find({ username => $username })
    || $users->search(\[ 'lower(username) = lower(?)', $username ])->first
    || $users->new_result({ username => $username });
}

# a format for the username, or undef
sub why_not_this_user {
  my ($user, $create) = @_;

  if (not $user->in_storage) {
      return undef if $create;
      return 'There is no user %s. Check the name, or add "-p admin" to create'
        .' that user as an administrator.';
  }

  my ($method) = grep { $user->$_ } qw/ldap radius tacacs/;
  my %name = (ldap => 'LDAP', radius => 'RADIUS', tacacs => 'TACACS+');
  return 'User %s logs in with '. $name{$method} .', so a password stored here'
    .' would not be used. Change the password on that server, or name another'
    .' user.' if $method;

  return 'User %s has a Permanent Token as the login method, and no password'
    .' login. Change the method in User Management first, or name another user.'
    if $user->token_auth_only;
  return 'User %s exists and is not an administrator, and "-p admin" only makes'
    .' a new user. Name another user to make one.'
    if $create and not $user->admin;
  return undef;
}

# a new user is the first of an install, as netdisco-deploy makes it
sub set_random_password {
  my $user = shift;
  my $password = substr(random_token(), 0, 24);

  # new credentials end the token, see credential_stamp
  $user->set_columns($user->in_storage
    ? { token => undef, token_from => undef, token_no_expire => \'false' }
    : { admin => \'true', port_control => \'true' });

  $user->set_column(password => (setting('safe_password_store')
    ? passphrase($password)->generate->rfc2307
    : Digest::MD5::md5_hex($password)));
  $user->update_or_insert;

  return $password;
}

true;
