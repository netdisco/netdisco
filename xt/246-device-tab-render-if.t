#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';
}

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Device;
use Dancer qw/:syntax :tests/;
use Dancer::Test;
use Dancer::Plugin::Ajax;

setting('no_auth' => 1);

# A general mechanism for device tabs that hide when the device has no data
# for them. The VRFs tab is the first user; Modules and L2/VXLAN domains could
# be later ones. A tab's render_if is called with the device row, and the
# /device route sends a request for a hidden tab to Details, because a hidden
# tab has no pane for the page to open.
#
# render_if(undef) must be true. A site-local device.tt copied before this
# change calls tab.render_if with no argument, and a tab that hid itself on
# that call would vanish from the page.

my $dev = bless {}, 'Fake::Device';

sub set_tabs { setting('_device_tabs' => [ @_ ]) }

subtest 'visible_device_tab__hidden_tab__returns_details' => sub {
    set_tabs({ tag => 'vrfs', render_if => sub { 0 } });
    is App::Netdisco::Web::Device::visible_device_tab('vrfs', $dev),
      'details', 'a tab with nothing to show opens Details';
};

subtest 'visible_device_tab__shown_tab__returns_it' => sub {
    set_tabs({ tag => 'vrfs', render_if => sub { 1 } });
    is App::Netdisco::Web::Device::visible_device_tab('vrfs', $dev),
      'vrfs', 'a tab with data opens as asked';
};

subtest 'visible_device_tab__unknown_tag__returns_it_unchanged' => sub {
    set_tabs({ tag => 'vrfs', render_if => sub { 0 } });
    is App::Netdisco::Web::Device::visible_device_tab('nosuch', $dev),
      'nosuch', 'a tag no tab registered is left to the existing handling';
};

subtest 'visible_device_tab__render_if_gets_the_device' => sub {
    my @seen;
    set_tabs({ tag => 'vrfs', render_if => sub { push @seen, $_[0]; 1 } });
    App::Netdisco::Web::Device::visible_device_tab('vrfs', $dev);
    is scalar @seen, 1, 'called once';
    is $seen[0], $dev, 'with the device row passed in';
};

subtest 'visible_device_tab__scalar_render_if__does_not_die' => sub {
    set_tabs({ tag => 'vrfs', render_if => 1 }, { tag => 'mods', render_if => 0 });
    is App::Netdisco::Web::Device::visible_device_tab('vrfs', $dev), 'vrfs', 'a true scalar shows the tab';
    is App::Netdisco::Web::Device::visible_device_tab('mods', $dev), 'details', 'a false scalar hides it';
};

subtest 'tab_redirect_needed__requested_tab__only_when_explicit_and_hidden' => sub {
    set_tabs({ tag => 'vrfs', render_if => sub { 0 } }, { tag => 'details', render_if => sub { 1 } });
    my $needed = \&App::Netdisco::Web::Device::tab_redirect_needed;
    ok $needed->('vrfs', $dev), 'an explicit hidden tab redirects';
    ok !$needed->(undef, $dev), 'no tab defaults to Details without a redirect';
    ok !$needed->('', $dev), 'an empty tab likewise';
    ok !$needed->('details', $dev), 'a shown tab does not redirect';
    ok !$needed->('nosuch', $dev), 'an unknown tab is left to the existing handling';
};

subtest 'device_tt__hidden_tab__no_form_link_or_pane' => sub {
    my ($out, $err) = render_template('device.tt', {
      settings => { _device_tabs => [
        { tag => 'vrfs', label => 'VRFs', render_if => sub { 0 } },
        { tag => 'details', label => 'Details', render_if => sub { 1 } },
      ] },
      netdisco_device => $dev,
      params => { tab => 'details' },
      uri_for => sub { $_[0] },
    });
    is $err, undef, 'renders';
    unlike $out, qr/vrfs_form/, 'no sidebar form for the hidden tab';
    unlike $out, qr/vrfs_link/, 'no tab link';
    unlike $out, qr/vrfs_pane/, 'no pane';
    like $out, qr/details_pane/, 'the shown tab keeps its pane';
};

subtest 'device_tt__render_if__called_with_netdisco_device' => sub {
    my @seen;
    my ($out, $err) = render_template('device.tt', {
      settings => { _device_tabs => [
        { tag => 'details', label => 'Details',
          render_if => sub { push @seen, $_[0]; 1 } },
      ] },
      netdisco_device => $dev,
      params => { tab => 'details' },
      uri_for => sub { $_[0] },
    });
    is $err, undef, 'renders';
    ok scalar @seen, 'the template called render_if';
    is $seen[0], $dev, 'with the device';
    is scalar(grep { $_ ne $dev } @seen), 0, 'in every loop';
};

# The /device route needs a device row, and protected routes need the DBIC
# auth provider, so the redirect is probed through a route that calls the same
# helper behind the real tenant forward. It is an ajax route because
# App::Netdisco::Web ends in a catch-all that would answer anything else
# first. return_url stands in for what the AuthN hook adds to params().
ajax '/ajax/xt-redirect-probe' => sub {
    params->{'return_url'} = '/somewhere';
    return redirect App::Netdisco::Web::Device::device_details_redirect_path();
};

# Dancer::Test drops X-Requested-With passed as a header; see xt/57.
$ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';

subtest 'device_details_redirect_path__tenant_url__keeps_only_query_params' => sub {
    my $response = dancer_response(GET => '/t/netdisco/ajax/xt-redirect-probe',
      { params => { q => '192.0.2.250', f => 'x', tab => 'vrfs' } });
    is $response->status, 302, 'redirects';
    my $location = $response->header('Location');
    my ($path, $query) = split /\?/, $location, 2;
    like $path, qr{/t/netdisco/device$}, 'to the tenant device page';
    is_deeply { map { split /=/, $_, 2 } split /&/, $query },
      { q => '192.0.2.250', f => 'x', tab => 'details' },
      'with the request query, tab replaced, and no splat or return_url';
};

subtest 'device_details_redirect_path__plain_url__keeps_only_query_params' => sub {
    my $response = dancer_response(GET => '/ajax/xt-redirect-probe',
      { params => { q => '192.0.2.250', tab => 'vrfs' } });
    my ($path, $query) = split /\?/, $response->header('Location'), 2;
    like $path, qr{/device$}, 'to the device page';
    is_deeply { map { split /=/, $_, 2 } split /&/, $query },
      { q => '192.0.2.250', tab => 'details' }, 'query only';
};

done_testing;
