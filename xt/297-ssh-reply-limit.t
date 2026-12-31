#!/usr/bin/env perl

# Over ssh_reply_limit the capture dies, so that part of a table is never stored as
# if it were the whole.
#
# The connection is faked, by running the command here. The rest is real.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Backend::Job;
use App::Netdisco::Transport::SSH ();
use App::Netdisco::Transport::SSH::Session ();
use App::Netdisco::SSHCollector::Platform::IOS ();
use App::Netdisco::Worker::Plugin::Arpnip::Nodes ();
use App::Netdisco::Worker::Plugin::Macsuck::Nodes ();
use Dancer qw/:moose :script !pass/;
use Time::HiRes 'time';

config->{logger} = 'null';

{
  package LocalSession;
  use parent -norequire, 'App::Netdisco::Transport::SSH::Session';
  our $replacement;
  our $last_pid;

  sub open_ex {
    my ($self, $options, @command) = @_;
    @command = ('/bin/sh', '-c', $replacement) if $replacement;
    @command = ('/bin/sh') if not @command;
    pipe my $child_in, my $in or die;
    pipe my $out, my $child_out or die;
    my $pid = fork // die "cannot fork: $!";
    if (not $pid) {
      open STDIN,  '<&', $child_in;
      open STDOUT, '>&', $child_out;
      close $_ for $in, $out, $child_in, $child_out;
      $SIG{PIPE} = 'DEFAULT';
      exec @command;
    }
    close $_ for $child_in, $child_out;
    close $in unless $options->{stdin_pipe};
    $last_pid = $pid;
    return (($options->{stdin_pipe} ? $in : undef), $out, undef, $pid);
  }
  sub DESTROY { }
}

sub connection { return bless { _timeout => 5, _error => 0, _error_prefix => [] }, 'LocalSession' }

# as Transport::SSH does
$SIG{CHLD} = 'IGNORE';
config->{ssh_reply_limit} = 1;

foreach my $method (qw/error open2pty open_ex system pipe_out/) {
  is(App::Netdisco::Transport::SSH::Session->can($method), Net::OpenSSH->can($method),
    "session__${method}__is_the_one_of_net_openssh");
}

{
  my $ssh = connection();
  is_deeply [$ssh->capture('printf', 'a\nb\nc')], ["a\n", "b\n", 'c'],
    'capture__list_context__returns_lines_with_their_ends';
  is scalar $ssh->capture('printf', 'a\nb'), "a\nb", 'capture__scalar_context__returns_the_text';
  is_deeply [$ssh->capture({ stdin_data => "echo one\necho two\n" })], ["one\n", "two\n"],
    'capture__stdin_data__runs_it';
  is_deeply [$ssh->capture({ stdin_data => ["echo one\n", "echo two\n"] })], ["one\n", "two\n"],
    'capture__stdin_data_as_list__runs_it';
  ok !$ssh->error, 'capture__good_command__leaves_no_error';
  is_deeply [$ssh->capture('true')], [], 'capture__no_output__returns_nothing';

  $ssh->capture('/bin/sh', '-c', 'echo x; exit 3');
  like $ssh->error, qr/exited with code 3/, 'capture__failed_command__sets_the_error';
}

{
  my $ssh = connection();
  my $length = length $ssh->capture('head', '-c', 1024 * 1024, '/dev/zero');
  is $length, 1024 * 1024, 'capture__reply_at_the_limit__is_returned_whole';

  my $started = time;
  my @reply = eval { $ssh->capture('yes') };
  like $@, qr/over 1 MB.*ssh_reply_limit/, 'capture__endless_reply__dies_naming_the_setting';
  is_deeply \@reply, [], 'capture__endless_reply__returns_none_of_it';
  cmp_ok time - $started, '<', 4, 'capture__endless_reply__does_not_wait_for_the_command';
  ok !kill(0, $LocalSession::last_pid), 'capture__endless_reply__ends_the_command';

  eval { $ssh->capture('/bin/sh', '-c', 'yes "" | head -c 60000') };
  like $@, qr/ssh_reply_limit/, 'capture__very_many_empty_lines__dies';
  is scalar(() = $ssh->capture('/bin/sh', '-c', 'yes "" | head -c 32768')), 32768,
    'capture__as_many_lines_as_the_limit_allows__returns_them';

  is scalar $ssh->capture('echo', 'again'), "again\n",
    'capture__after_an_endless_reply__still_works';
}

{
  my $ssh = connection();
  my $reply = $ssh->capture({ timeout => 1 }, '/bin/sh', '-c', 'echo part; exec 1>&-; true');
  is $reply, "part\n", 'capture__command_ends_in_time__returns_it';
  $ssh->capture({ timeout => 1 }, '/bin/sh', '-c', 'echo part; sleep 2');
  like $ssh->error, qr/timed out/, 'capture__silent_command__times_out';
}

{
  local config->{ssh_reply_limit} = 0;
  my $ssh = connection();
  is length $ssh->capture('head', '-c', 3 * 1024 * 1024, '/dev/zero'), 3 * 1024 * 1024,
    'capture__no_limit__returns_all_of_it';
}

# session_for makes connections of this class
{
  no warnings qw/redefine once/;
  my $made;
  local *App::Netdisco::Transport::SSH::get_device = sub {
    return App::Netdisco::DB->resultset('Device')->new_result({ ip => $_[0] }) };
  local *App::Netdisco::Transport::SSH::Session::new = sub { $made = $_[0]; return connection() };
  local config->{device_auth} = [{ driver => 'cli', platform => 'IOS' }];
  App::Netdisco::Transport::SSH->session_for('192.0.2.77');
  is $made, 'App::Netdisco::Transport::SSH::Session',
    'session_for__any_device__connects_with_the_limited_class';
}

# whole jobs, with a platform that does not look at $ssh->error (IOS arpnip) and
# one that returns nothing when there is one

{ package MyWorker;
  use Moo;
  with 'App::Netdisco::Worker::Runner';
}

config->{device_auth} = [{ driver => 'cli', platform => 'IOS' }];
config->{dns}->{no} = ['0.0.0.0/0'];
config->{store_vrfs} = 0;

my %row = (
  arpnip  => 'Internet  192.0.2.10   13   0011.2233.4401  ARPA FastEthernet0/1',
  macsuck => '  10    0011.2233.4401    DYNAMIC     Gi1/0/1',
);

sub run_job {
  my ($action, $command) = @_;
  delete @{ vars() }{qw/fwtable arps timestamp hook_data/};
  my @stored;

  my $device = App::Netdisco::DB->resultset('Device')->new_result({
    ip => '192.0.2.1', name => 'sw1', layers => '00000110', snmp_ver => 2 });
  $device->in_storage(1);
  $device->{_column_data}{"since_last_$action"} = 0;

  no warnings qw/redefine once/;
  local $LocalSession::replacement = $command;
  my $session = MySession->new(ssh => connection(), auth => {}, host => '192.0.2.1',
    platform => App::Netdisco::SSHCollector::Platform::IOS->new);
  my $nodes = 'App::Netdisco::Worker::Plugin::' . ucfirst($action) . '::Nodes';
  no strict 'refs';
  local *App::Netdisco::Transport::SSH::session_for = sub { return $session };
  local *{"${nodes}::retire_unvouched_arps"} = sub { return 0 } if $action eq 'arpnip';
  local *App::Netdisco::DB::Result::Device::update = sub { return $_[0] };
  local *App::Netdisco::DB::Result::Device::ports = sub { return FakePorts->new };
  local *{"${nodes}::store_arp"} = sub { push @stored, $_[0] };
  local *{"${nodes}::store_node"} = sub { push @stored, [@_] };
  local *{"${nodes}::sanity_macs"} = sub { return $_[1] };
  local *{"${nodes}::sanity_vlans"} = sub { return keys %{ $_[1] || {} } };

  my $job = App::Netdisco::Backend::Job->new({
    job => 0, device => $device, action => "${action}::nodes" });
  MyWorker->new->run($job);
  return ($job, \@stored);
}

{ package FakePorts;
  sub new { return bless {}, $_[0] }
  sub all { return () }
  sub AUTOLOAD { return $_[0] }
  sub DESTROY { }
}

foreach my $action (sort keys %row) {
  my ($job, $stored) = run_job($action, "echo '$row{$action}'");
  is $job->status, 'done', "${action}__short_reply__is_done" or diag $job->log;
  is scalar @$stored, 1, "${action}__short_reply__stores_the_row";

  ($job, $stored) = run_job($action, "yes '$row{$action}'");
  is $job->status, 'error', "${action}__endless_reply__ends_in_error";
  like $job->log, qr/ssh_reply_limit/, "${action}__endless_reply__says_why";
  is_deeply $stored, [], "${action}__endless_reply__stores_none_of_it";
}

done_testing;
