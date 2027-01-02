#!/usr/bin/env perl

use strict;
use warnings;

# The top bar never folded, so in a narrow window (below 700 to 900 pixels, by the
# length of the name and the menus shown) the user menu was past its right hand
# end, and the bar is fixed, so nothing could scroll to it.
#
# This checks the markup Bootstrap needs to fold it. How it looks is for a
# browser.

use Test::More 0.88;
use lib 'xt/lib';
use Test::Netdisco::Snapshot qw/render_template stash_for/;

sub render_main {
  my $stash = stash_for('layouts/main.tt');
  delete $stash->{session} if shift;
  my ($html, $error) = render_template('layouts/main.tt', $stash);
  die "layouts/main.tt failed to render: $error" if $error;
  my ($nav) = $html =~ m{(<nav .*?</nav>)}s;
  return $nav;
}

my $nav = render_main();
my ($classes) = $nav =~ m/<nav class="([^"]+)"/;
my %has = map {($_ => 1)} split m/\s+/, $classes;
ok !$has{'navbar-expand'}, 'the bar is not held open at every width';
ok $has{'navbar-expand-md'}, 'it opens out from the md width';

my ($button) = $nav =~ m{(<button[^>]*\bnavbar-toggler\b[^>]*>)};
ok $button, 'there is a button for the folded menu';
$button ||= '';
like $button, qr/data-bs-toggle="collapse"/, 'which Bootstrap drives';
like $button, qr/aria-expanded="false"/, 'starts closed';
like $button, qr/aria-label="[^"]+"/, 'and has a name for a screen reader';

my ($target)   = $button =~ m/data-bs-target="#([^"]+)"/;
my ($controls) = $button =~ m/aria-controls="([^"]+)"/;
$target ||= 'none';
is $controls, $target, 'what it says it controls is what it opens';

my ($before, $menu) = split m/<div[^>]*\bid="nd_navbar-menu"[^>]*>/, $nav;
$menu ||= '';
like $before, qr/class="navbar-brand"/, 'the name stays in the bar';
like $menu, $_->[1], "$_->[0] is in the menu"
  for ['Reports', qr/>Reports </], ['Admin', qr/>Admin </],
      ['the search box', qr/id="nq"/], ['Log Out', qr/>Log Out</];

like $nav, qr{<ul[^>]*\bdropdown-menu-end\b[^>]*>(?:(?!</ul>).)*>Log Out<}s,
  'the list at the end of the bar opens away from the edge';

# someone signed out has no menu to open
my $signed_out = render_main('signed out');
like $signed_out, qr/class="navbar-brand"/, 'signed out, the name is there';
unlike $signed_out, qr/navbar-toggler|navbar-collapse/, 'and no button for an empty menu';

done_testing;
