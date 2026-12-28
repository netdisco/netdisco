#!/usr/bin/env perl

# request_limit answers 413 to a body over the limit before Dancer reads it.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web::RequestLimit 'request_limit';
use Dancer qw/:script !pass/;
use File::Slurper 'read_text';
use IO::File ();

config->{logger} = 'null';
my $MB = 1024 * 1024;
is_deeply setting('request_size_limits'), { default => 4, api => 32 },
  'request_size_limits__as_shipped__has_both';

my $passed;
my $app = request_limit(sub { $passed++; return [200, [], ['ok']] });

sub answer {
  my ($path, $type, $size) = @_;
  $passed = 0;
  return $app->({ REQUEST_METHOD => 'POST', PATH_INFO => $path,
    CONTENT_TYPE => $type, CONTENT_LENGTH => $size });
}

my $FORM = 'application/x-www-form-urlencoded';
my $JSON = 'application/json';
my @cases = (
  ['no_body',              '/login', $FORM, undef,        200],
  ['empty_length',         '/login', $FORM, '',           200],
  ['form_at_limit',        '/login', $FORM, 4 * $MB,      200],
  ['form_over_limit',      '/login', $FORM, 4 * $MB + 1,  413],
  ['exponent_in_length',   '/login', $FORM, '1e9',        413],
  ['json_outside_api',     '/login', $JSON, 4 * $MB + 1,  413],
  ['api_json_at_limit',    '/api/v1/queue/jobs', $JSON, 32 * $MB, 200],
  ['api_json_with_charset', '/api/v1/queue/jobs', "$JSON; charset=utf-8", 32 * $MB, 200],
  ['api_json_over_limit',  '/api/v1/queue/jobs', $JSON, 32 * $MB + 1, 413],
  ['api_form_over_limit',  '/api/v1/queue/jobs', $FORM, 5 * $MB, 413],
  ['api_under_web_path',   '/netdisco/api/v1/queue/jobs', $JSON, 32 * $MB, 200],
  ['api_of_tenant',        '/t/blue/api/v1/queue/jobs', $JSON, 32 * $MB, 200],
);

foreach my $case (@cases) {
  my ($name, $path, $type, $size, $status) = @$case;
  is answer($path, $type, $size)->[0], $status, "request_limit__${name}__answers_$status";
  is $passed, ($status == 200 ? 1 : 0),
    "request_limit__${name}__" . ($status == 200 ? 'reaches' : 'does_not_reach') . '_the_app';
}

{
  my $body;
  my $form_app = request_limit(sub { local $/; my $in = $_[0]{'psgi.input'}; $body = <$in>; return [200, [], []] });
  my $send = sub {
    my ($type, $text) = @_;
    $body = undef;
    open my $input, '<', \$text or die $!;
    bless $input, 'IO::File';
    return $form_app->({ PATH_INFO => '/login', CONTENT_TYPE => $type,
      CONTENT_LENGTH => length $text, 'psgi.input' => $input })->[0];
  };
  my $form = join '&', map { "f$_=" } 1 .. 10_001;
  is $send->($FORM, $form), 200, 'request_limit__form_of_10001_fields__is_the_most';
  is $body, $form, 'request_limit__form__is_left_to_be_read_again';
  is $send->($FORM, "$form&x=&y="), 413, 'request_limit__form_of_more_fields__answers_413';
  is $send->($FORM, "$form;x=;y="), 413, 'request_limit__semicolons__count_as_well';
  is $send->('multipart/form-data; boundary=x', "\r\n" x 40_001), 413,
    'request_limit__multipart_of_very_many_lines__answers_413';
  is $send->($JSON, "$form&x=&y="), 200, 'request_limit__json__has_no_fields_to_count';
}

my $refused = answer('/api/v1/queue/jobs', $FORM, 5 * $MB);
is_deeply $refused->[1], ['Content-Type' => 'application/json'],
  'request_limit__api__answers_json';
like from_json($refused->[2][0])->{error}, qr/limit of 4 MB.*Content-Type: application\/json/,
  'request_limit__api_form__says_how_to_get_the_higher_limit';
like answer('/login', $FORM, 5 * $MB)->[2][0], qr/^The request is over the limit of 4 MB/,
  'request_limit__page__says_which_limit';

config->{request_size_limits} = { default => 0, api => 1 };
is answer('/login', $FORM, 900 * $MB)->[0], 200, 'request_limit__zero__is_no_limit';
is answer('/api/v1/x', $JSON, 2 * $MB)->[0], 413, 'request_limit__changed_setting__is_used';

foreach my $plain ('no', 'off', 10, [4]) {
  config->{request_size_limits} = $plain;
  is eval { answer('/login', $FORM, 900 * $MB)->[0] }, 200,
    'request_limit__setting_that_is_not_a_list_of_limits__is_no_limit';
}

like read_text('bin/netdisco-web-fg'), qr/\[ \\&request_limit \],.*Middleware::ReverseProxy/s,
  'netdisco_web_fg__middleware__has_the_limit';

done_testing;
