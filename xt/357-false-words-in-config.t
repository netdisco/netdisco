#!/usr/bin/env perl

# YAML reads no, off and a quoted false as text, and text counts as true, so
# "no_auth: no" switched logins off. For a setting that is true or false as
# shipped, those words are read as false, with a warning.
#
# The first part loads the application with such a deployment.yml. The second
# tests the helper with its edge cases.

use strict;
use warnings;

use File::Temp ();
use File::Spec::Functions 'catfile';

my $envdir;
BEGIN {
  $envdir = File::Temp->newdir(CLEANUP => 1);
  open my $env, '>', catfile("$envdir", 'testing.yml') or die "cannot write the test environment file: $!";
  print $env join "\n", 'no_auth: no', 'trust_remote_user: Off', 'validate_remote_user: "false"',
    'trust_x_remote_user: false', 'safe_password_store: yes', 'domain_suffix: no', '';
  close $env;
  $ENV{DANCER_ENVDIR} = "$envdir";
  $ENV{DANCER_ENVIRONMENT} = 'testing';
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::Configuration 'read_false_words_as_false';
use Dancer qw/:script !pass/;

ok !setting('no_auth'), 'config__no_auth_no__is_false';
ok !setting('trust_remote_user'), 'config__setting_off_in_capitals__is_false';
ok !setting('validate_remote_user'), 'config__setting_quoted_false__is_false';
ok !setting('trust_x_remote_user'), 'config__setting_false__is_false';
ok  setting('safe_password_store'), 'config__setting_yes__is_still_true';

my $true  = bless do { \(my $t = 1) }, 'JSON::PP::Boolean';
my $false = bless do { \(my $f = 0) }, 'JSON::PP::Boolean';
my %shipped = (on_as_shipped => $true, off_as_shipped => $false, text => 'word', list => []);

my %config = (on_as_shipped => 'NO', off_as_shipped => 'off', text => 'no', list => ['no'], unknown => 'no');
is_deeply [ read_false_words_as_false(\%config, \%shipped) ], [qw/off_as_shipped on_as_shipped/],
  'readFalseWordsAsFalse__true_or_false_settings__are_named';
is_deeply \%config, { on_as_shipped => 0, off_as_shipped => 0, text => 'no', list => ['no'], unknown => 'no' },
  'readFalseWordsAsFalse__other_settings__are_left_alone';

%config = (on_as_shipped => 'yes', off_as_shipped => 1);
is_deeply [ read_false_words_as_false(\%config, \%shipped) ], [], 'readFalseWordsAsFalse__true_words__are_left_alone';
%config = (on_as_shipped => '', off_as_shipped => 0);
is_deeply [ read_false_words_as_false(\%config, \%shipped) ], [], 'readFalseWordsAsFalse__false_values__are_left_alone';
is_deeply [ read_false_words_as_false({ on_as_shipped => 'no' }, undef) ], [], 'readFalseWordsAsFalse__no_shipped_config__changes_nothing';

done_testing;
