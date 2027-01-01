#!/usr/bin/env perl

# The url of an http hook is a template, and name, location and contact are
# text that the device sets. A url that holds a space or a control character
# once the template is filled in is not sent.

use strict; use warnings;
no warnings 'once'; # local *glob = sub {} overrides below are single-use by design

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Worker::Plugin::Hook::HTTP ();
use HTTP::Tiny;
use MIME::Base64 'encode_base64';
use Dancer qw/:moose :script !pass/;

{
  package FakeJob;
  sub new { my ($class, %vals) = @_; return bless {%vals}, $class }
  sub extra { $_[0]->{extra} }
  sub subaction { return }
  sub is_cancelled { 0 }
  sub is_offline { 0 }
  sub only_namespace { return }
  sub device { return }
}

my $worker = vars->{'workers'}->{'hook'}->{'main'}->{'http'}->{0}->[0];

my @sent;

sub run_hook {
  my ($action_conf, $event_data) = @_;
  my (%client_args, $client, $request);
  @sent = ();

  my $orig_new = \&HTTP::Tiny::new;
  local *HTTP::Tiny::new = sub {
    my ($class, %args) = @_;
    %client_args = %args;
    $client = $orig_new->($class, %args);
    return $client;
  };
  local *HTTP::Tiny::request = sub {
    my ($self, $method, $url, $options) = @_;
    $request = { url => $url, content => $options->{'content'} };
    push @sent, $url;
    return { success => 1, status => 200, reason => 'OK' };
  };

  my $extra = encode_base64( to_json({
    event_data  => ($event_data || { ip => '192.0.2.1' }),
    action_conf => $action_conf,
  }), '' );
  my $status = $worker->( FakeJob->new( extra => $extra ) );

  return ($status, $client, \%client_args, $request);
}

my $template = 'https://hook.example.com/devices/[% name %]/event';

my %refused = (
  line_break => "sw1\r\ncore",
  space      => 'sw1 core',
  tab        => "sw1\tcore",
  nul        => "sw1\0core",
  delete     => "sw1\x7Fcore",
);

foreach my $what (sort keys %refused) {
  subtest "hook_http__url_field_holds_${what}__sends_nothing" => sub {
    my ($status) = run_hook({ url => $template }, { name => $refused{$what} });
    is $status->status, 'error', 'the job ends in an error';
    is_deeply \@sent, [], 'no request is made';
    like $status->log, qr/\| uri/, 'the message names the uri filter';
    unlike $status->log, qr/sw1|[\x00-\x1F\x7F]/, 'and does not repeat the text';
  };
}

subtest 'hook_http__url_field_through_uri_filter__sends_it_encoded' => sub {
  my ($status) = run_hook(
    { url => 'https://hook.example.com/devices/[% name | uri %]/event' },
    { name => $refused{line_break} });
  is $status->status, 'done', 'the hook ran';
  is_deeply \@sent, ['https://hook.example.com/devices/sw1%0D%0Acore/event'],
    'with the field percent-encoded';
};

subtest 'hook_http__plain_field__sends_url_unchanged' => sub {
  my ($status) = run_hook({ url => $template }, { name => 'sw1.example.com' });
  is $status->status, 'done', 'the hook ran';
  is_deeply \@sent, ['https://hook.example.com/devices/sw1.example.com/event'], 'to the same url as before';
};

subtest 'hook_http__url_ends_in_newline__sends_it_trimmed' => sub {
  my ($status) = run_hook({ url => "https://hook.example.com/event\n" });
  is $status->status, 'done', 'the hook ran';
  is_deeply \@sent, ['https://hook.example.com/event'], 'without the line end of a YAML block';
};

subtest 'hook_http__url_not_a_template_holds_space__sends_nothing' => sub {
  my ($status) = run_hook({ url => 'https://hook.example.com/a b', url_is_template => 0 });
  is $status->status, 'error', 'the job ends in an error';
  is_deeply \@sent, [], 'no request is made';
};

subtest 'hook_http__url_is_blank__is_reported_as_missing' => sub {
  my ($status) = run_hook({ url => '  ' });
  is $status->status, 'error', 'the job ends in an error';
  like $status->log, qr/missing url/, 'that says the url is missing';
  is_deeply \@sent, [], 'no request is made';
};

subtest 'hook_http__url_template_is_unfinished__says_to_check_the_url' => sub {
  my ($status) = run_hook({ url => 'https://hook.example.com/[% ip' });
  is $status->status, 'error', 'the job ends in an error';
  like $status->log, qr/unfinished \[% %\]/, 'that names an unfinished tag';
  is_deeply \@sent, [], 'no request is made';
};

done_testing;
