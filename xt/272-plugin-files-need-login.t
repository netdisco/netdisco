#!/usr/bin/env perl

use strict;
use warnings;

# A plugin's own script and stylesheet are routes that need a login, unlike the
# shipped ones, which the web server hands out itself. The layout asked for them
# on the login page too, was sent the login page in place of each, and the
# browser console showed "Unexpected token '<'" for every plugin script.
#
# The files stay behind the login, which the second half checks, so the tags are
# what has to go.

use Test::More 0.88;
use lib 'xt/lib';
# this checkout's templates, not those of an installed release
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use Dancer::Test;
use Test::Netdisco::Snapshot qw/render_template stash_for/;

my $TAG = qr{/plugin/mysite/mysite\.(js|css)};

set _additional_javascript => ['mysite'];
set _additional_css => ['mysite'];

my $login = dancer_response(GET => '/login');
is $login->status, 200, 'the login page is shown';
like $login->content, qr{name="password"}, 'with its form';
like $login->content, qr{/javascripts/netdisco\.js}, 'and the shipped scripts';
unlike $login->content, $TAG, 'but it asks for no plugin file';

foreach my $type (qw/js css/) {
  my $file = dancer_response(GET => "/plugin/mysite/mysite.$type");
  like $file->content, qr{name="password"},
    "a plugin's $type is still not served without a login";
}

# signed in, every page asks for them as before
my $stash = stash_for('layouts/main.tt');
$stash->{settings}->{_additional_javascript} = ['mysite'];
$stash->{settings}->{_additional_css} = ['mysite'];
my ($html, $error) = render_template('layouts/main.tt', $stash);
is $error, undef, 'the layout renders for someone signed in';
is_deeply [ $html =~ m/$TAG/g ], [qw/css js/], 'with the stylesheet and then the script';

done_testing;
