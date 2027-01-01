#!/usr/bin/env perl

# Netdisco asks for a Message-Authenticator in RADIUS replies, and checks it. A
# reply without one is refused unless require_message_authenticator is false,
# as not all servers send one.
#
# The server here is a small one on the loopback address. The rest is real.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web::Auth::Provider::DBIC;
use Dancer qw/:script !pass/;
use Digest::HMAC_MD5 'hmac_md5';
use Digest::MD5 'md5';
use IO::Socket::INET;

config->{logger} = 'null';
cmp_ok(Authen::Radius->VERSION, '>=', 0.37, 'authen_radius__version__is_the_one_required');

my $SECRET = 'placeholder';
my (@warnings, @errors);
{
  no warnings 'redefine';
  *App::Netdisco::Web::Auth::Provider::DBIC::warning = sub { push @warnings, @_ };
  *App::Netdisco::Web::Auth::Provider::DBIC::error   = sub { push @errors, @_ };
}

# answers one request; $form is good, bad or none for its Message-Authenticator
sub login {
  my ($code, $form, %settings) = @_;
  my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', Proto => 'udp')
    or plan skip_all => "no loopback socket: $!";
  pipe my $from_server, my $to_test or die $!;
  my $pid = fork // die $!;
  if (not $pid) {
    $server->recv(my $request, 4096);
    my (undef, $id, $length, $authenticator) = unpack 'CCna16', $request;
    my ($signed, $at) = (0, 20);
    while ($at < $length) {
      my ($type, $size) = unpack 'CC', substr $request, $at;
      $signed = 1 if $type == 80;
      $at += $size;
    }
    my $attributes = ($form eq 'none' ? '' : pack('CC', 80, 18) . "\0" x 16);
    my $head = pack 'CCn', $code, $id, 20 + length $attributes;
    my $mac = hmac_md5($head . $authenticator . $attributes, $form eq 'good' ? $SECRET : 'other');
    substr $attributes, 2, 16, $mac if $attributes;
    $server->send($head . md5($head . $authenticator . $attributes . $SECRET) . $attributes);
    print $to_test $signed; close $to_test;
    require POSIX; POSIX::_exit(0);
  }
  close $to_test;
  config->{radius} = { server => '127.0.0.1:'. $server->sockport, secret => $SECRET, timeout => 3, %settings };
  @warnings = @errors = ();
  my $result = App::Netdisco::Web::Auth::Provider::DBIC->match_with_radius('pw', 'alice');
  my $signed = <$from_server>;
  waitpid $pid, 0;
  return ($result ? 1 : 0, $signed);
}

my ($ACCEPT, $REJECT) = (2, 3);
my ($result, $signed) = login($ACCEPT, 'good');
is $result, 1, 'match_with_radius__signed_accept__is_a_login';
is $signed, 1, 'match_with_radius__request__is_signed';
is_deeply \@warnings, [], 'match_with_radius__signed_accept__does_not_warn';

is((login($REJECT, 'good'))[0], 0, 'match_with_radius__signed_reject__is_no_login');
is((login($REJECT, 'none'))[0], 0, 'match_with_radius__unsigned_reject__is_no_login');
is((login($ACCEPT, 'bad'))[0], 0, 'match_with_radius__accept_with_wrong_signature__is_no_login');

is((login($ACCEPT, 'none'))[0], 0, 'match_with_radius__unsigned_accept__is_no_login');
like $errors[0], qr/alice refused: the reply has no Message-Authenticator.*require_message_authenticator: false/,
  'match_with_radius__unsigned_accept__says_why_and_names_the_setting';

my @strict = (require_message_authenticator => 1);
is((login($ACCEPT, 'none', @strict))[0], 0, 'match_with_radius__unsigned_accept_when_required__is_no_login');
is((login($ACCEPT, 'good', @strict))[0], 1, 'match_with_radius__signed_accept_when_required__is_a_login');

my @lenient = (require_message_authenticator => 0);
is((login($ACCEPT, 'none', @lenient))[0], 1, 'match_with_radius__unsigned_accept_when_not_required__is_a_login');
like $warnings[0], qr/sends no Message-Authenticator.*remove require_message_authenticator: false/,
  'match_with_radius__unsigned_accept_when_not_required__warns_with_the_setting';
login($ACCEPT, 'none', @lenient);
is_deeply \@warnings, [], 'match_with_radius__second_unsigned_accept__does_not_warn_again';
is((login($ACCEPT, 'none', require_message_authenticator => ''))[0], 1,
  'match_with_radius__unsigned_accept_when_set_to_empty__is_a_login');
is((login($ACCEPT, 'bad', @lenient))[0], 0, 'match_with_radius__wrong_signature_when_not_required__is_no_login');

done_testing;
