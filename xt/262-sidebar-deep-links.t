#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;

# A link into the Ports tab that named none of its options, such as
# /device?tab=ports&q=switch from a bookmark, a ticket or an external_links
# entry, opened it with every column off and "free if down for" on 1 day,
# and the tab then kept that in its cookie for a year. The before_template
# hook in App::Netdisco::Web folds the address into the sidebar's defaults,
# and it read every option the address left out as unticked, which is right
# for a form (an unticked checkbox is not sent) and wrong for a link. The
# selects had no value either, so the browser showed their first choices.
#
# A form always sends every one of its selects, radios and text fields, so an
# address missing any of those is now read as a link: it sets what it names, and the
# rest keep their defaults, the user's saved ones included. The Search
# redirect for a MAC address is such a link (c_mac, c_nodes and c_neighbors),
# and it no longer switches every other column off. A sidebar of checkboxes
# alone cannot tell a link from a form with every box unticked, so it reads
# the address as a form, as before.
#
# The Ports sidebar also listed every port state as chosen whatever the
# address said, so port_state=free could not be linked to: the form sent all
# four states when it loaded the tab.
#
# As in xt/61, the probes run the hooks a render would and report what they
# left, so no database is needed. A probe path ends in the two segments the
# real page's sidebar key is derived from.

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';
}

use App::Netdisco;

# two more Ports columns, as a site adds them: a custom field, whose default
# ends up as '', and a plugin's, 'on'. no shipped column has either, so without
# these the tests missed a form being read as a link
BEGIN {
    require Dancer;
    Dancer::config()->{custom_fields}
      = { device => [], device_port => [ { name => 'socket', label => 'Wall Socket' } ] };

    package XtPortColumn;
    use Dancer ':syntax';
    use App::Netdisco::Web::Plugin;
    register_device_port_column({
      name => 'xt_rack', label => 'Rack', position => 'right', default => 'on' });
}

use App::Netdisco::Web;
use Dancer qw/:syntax :tests/;
use Dancer::Test;
use Dancer::Plugin::Ajax;
use Dancer::Factory::Hook;
use Dancer::Cookie;
use JSON::PP ();
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';

setting('no_auth' => 1);

foreach my $path (qw{/ajax/xtprobe/device/ports /ajax/xtprobe/search/port /ajax/xtprobe/search/node}) {
    ajax $path => sub {
        my $tokens = {};
        Dancer::Factory::Hook->execute_hooks('before_template_render', $tokens);
        my $key = var('sidebar_key');
        return JSON::PP->new->canonical->encode({
          sidebar => var('sidebar_defaults')->{$key},
          port_state => [ sort keys %{ $tokens->{port_state_lkp} || {} } ],
          links => { map {($_ => $tokens->{$_})} qw/device_ports search_node search_port/ },
        });
    };
}

# Dancer::Test keeps the cookies one request sets for the next, and the Ports
# tab saves its view in one, so every probe starts from an empty jar
my $last;
sub probe {
    my ($path, $query, $cookie) = @_;
    %{ Dancer::Cookies->cookies } = ();
    Dancer::Cookies->cookies->{'nd_ports-form'}
      = Dancer::Cookie->new(name => 'nd_ports-form', value => $cookie) if $cookie;
    local $ENV{HTTP_X_REQUESTED_WITH} = 'XMLHttpRequest';
    $last = dancer_response(GET => "/ajax/xtprobe/$path" . $query);
    return JSON::PP->new->decode($last->content);
}

sub saved_view {
    my $c = Dancer::Cookies->cookies->{'nd_ports-form'};
    return $c ? $c->value : undef;
}

sub ports { return probe('device/ports', @_) }

subtest 'ports__link_naming_no_options__keeps_the_defaults' => sub {
    my $s = ports('?q=192.0.2.1&tab=ports')->{sidebar};

    is $s->{c_port}, 'checked', 'the Port column stays on';
    is $s->{c_name}, 'checked', 'and the Name column';
    is $s->{c_mac}, undef, 'a column off by default stays off';
    is $s->{age_num}, 3, 'free if down for keeps its number';
    is $s->{age_unit}, 'months', 'and its unit';
};

subtest 'ports__link_naming_some_columns__adds_them_and_keeps_the_rest' => sub {
    # the shape of the Search redirect for a MAC address found on one port
    my $s = ports('?q=192.0.2.1&f=Gi1/0/1&c_mac=on&c_nodes=on&c_neighbors=on')->{sidebar};

    is $s->{c_mac}, 'on', 'the column the link names is on';
    is $s->{c_nodes}, 'on', 'and the next';
    is $s->{c_port}, 'checked', 'the Port column it does not name stays on';
    is $s->{age_num}, 3, 'free if down for keeps its number';
    is $s->{age_unit}, 'months', 'and its unit';
};

subtest 'ports__link_naming_free_if_down_for__keeps_the_columns' => sub {
    # a link to a switch's free ports over six months names the selects it
    # wants, but not every option a form sends, so it is still a link
    my $s = ports('?q=192.0.2.1&port_state=free&age_num=6&age_unit=months')->{sidebar};

    is $s->{c_port}, 'checked', 'the Port column stays on';
    is $s->{age_num}, 6, 'the number the link names is used';
    is $s->{age_unit}, 'months', 'and its unit';
};

subtest 'ports__link_naming_no_options__keeps_the_saved_choices' => sub {
    my $saved = 'c_mac=on&age_num=2&age_unit=weeks&mac_format=Cisco';
    my $s = ports('?q=192.0.2.1', $saved)->{sidebar};

    is $s->{c_mac}, 'on', 'a column the user turned on stays on';
    is $s->{c_port}, undef, 'and one the user turned off stays off';
    is $s->{age_num}, 2, 'the saved free-if-down-for number is kept';
    is $s->{age_unit}, 'weeks', 'and its unit';
};

subtest 'ports__link_naming_a_port__leaves_out_a_saved_not_and_partial' => sub {
    # a saved "Not" would show every port but the one the link is for
    my $saved = 'c_name=on&age_num=2&age_unit=weeks&mac_format=Cisco&invert=on&partial=on';
    my $link = '?q=192.0.2.1&f=Gi1/0/1';

    # by hand, and as the Search redirect for a MAC address does
    foreach my $address ($link, "$link&c_mac=on&c_nodes=on&c_neighbors=on") {
        my $s = ports($address, $saved)->{sidebar};
        ok !$s->{invert}, "$address: Not is off";
        ok !$s->{partial}, 'and Partial Match';
        is $s->{c_name}, 'on', 'a saved column is kept';
        is $s->{age_num}, 2, 'and so is free if down for';
    }

    my $s = ports("$link&invert=on", $saved)->{sidebar};
    is $s->{invert}, 'on', 'a link that says Not gets it';
    ok !$s->{partial}, 'but not the Partial Match it does not name';

    is ports('?q=192.0.2.1&f=', $saved)->{sidebar}->{invert}, 'on',
      'a link with no port keeps the saved Not';
};

# The links Netdisco draws start with the device_ports token, which names every
# option with its saved value. With "Not" in it too, a port in a search result
# or a report opened every port but that one.
my $not_saved = 'c_name=on&age_num=2&age_unit=weeks&mac_format=Cisco&invert=on&partial=on';

sub drawn_link {
    my ($path, $query) = @_;
    my $link = probe($path, $query, $not_saved)->{links}->{device_ports};
    $link =~ s/^[^?]*//;
    return $link;
}

subtest 'ports__link_drawn_to_a_port__opens_that_port' => sub {
    my %pages = (
      'on another page' => drawn_link('search/port', '?q=Studio&partial=on'),
      'on the Ports tab with Not ticked' => drawn_link('device/ports', "?q=192.0.2.2&f=&$not_saved"),
    );
    foreach my $page (sort keys %pages) {
        my $s = ports("$pages{$page}&q=192.0.2.1&f=Gi1/0/1", $not_saved)->{sidebar};
        ok !$s->{invert}, "$page: Not is off";
        ok !$s->{partial}, "$page: and Partial Match";
        is $s->{c_name}, 'on', "$page: a saved column is kept";
        ok !$s->{c_port}, "$page: and one turned off stays off";
        is $s->{age_num}, 2, "$page: and free if down for is kept";
    }
};

subtest 'ports__link_drawn_to_a_device__keeps_a_saved_not_and_partial' => sub {
    my $s = ports(drawn_link('search/port', '?q=Studio') . '&q=192.0.2.1', $not_saved)->{sidebar};

    is $s->{invert}, 'on', 'Not stays ticked';
    is $s->{partial}, 'on', 'and Partial Match';
    is $s->{c_name}, 'on', 'and a saved column';
    is saved_view(), $not_saved, 'and the saved view is left alone';

    $s = ports(drawn_link('search/port', '?q=Studio') . '&q=192.0.2.1&invert=on')->{sidebar};
    is $s->{invert}, 'on', 'a link that says Not gets it with nothing saved';
    is saved_view(), undef, 'and it is not saved';
};

subtest 'ports__form_with_not__is_what_the_form_says' => sub {
    my $form = '?q=192.0.2.1&prefer=&mac_format=Cisco&age_num=2&age_unit=weeks';

    foreach my $f ('', 'Gi1/0/1') {
        my $s = ports("$form&f=$f&invert=on")->{sidebar};
        is $s->{invert}, 'on', "filter '$f': ticked is on";
        like saved_view(), qr/(?:^|&)invert=on(?:&|$)/, 'and is saved';

        $s = ports("$form&f=$f", $not_saved)->{sidebar};
        ok !$s->{invert}, "filter '$f': unticked is off";
        ok !$s->{partial}, 'and so is Partial Match';
        unlike saved_view(), qr/(?:invert|partial)=on/, 'and that is saved';
    }
};

subtest 'search_links__partial__is_still_named' => sub {
    local setting('sidebar_defaults')->{'search_node'}->{'partial'} = { default => 'checked' };
    my $links = probe('device/ports', '?q=192.0.2.1', $not_saved)->{links};

    like $links->{$_}, qr/[?&]partial=checked(?:&|$)/, $_ for qw/search_node search_port/;
};

subtest 'node_search__link_with_f__keeps_partial' => sub {
    # f names a port only on the Ports tab
    local setting('sidebar_defaults')->{'search_node'}->{'partial'} = { default => 'checked' };
    my $s = probe('search/node', '?q=192.0.2.9&f=Gi1/0/1')->{sidebar};

    is $s->{partial}, 'checked', 'the default stays';
};

subtest 'ports__form_address__reads_missing_checkboxes_as_unticked' => sub {
    # what the sidebar form sends, and what a bookmark of its view holds
    my $s = ports('?q=192.0.2.1&f=&c_mac=on&mac_format=IEEE&age_num=6&age_unit=weeks')->{sidebar};

    is $s->{c_mac}, 'on', 'the ticked column is on';
    is $s->{c_port}, undef, 'an unticked column is off';
    is $s->{age_num}, 6, 'the chosen number is used';
    is $s->{age_unit}, 'weeks', 'and the chosen unit';
};

subtest 'ports__link__leaves_the_saved_view_alone' => sub {
    my $saved = 'c_mac=on&age_num=2&age_unit=weeks&mac_format=Cisco';
    ports('?q=192.0.2.1&c_nodes=on', $saved);

    is saved_view(), $saved,
      'the cookie still holds what the user chose, not the link';
};

subtest 'ports__form_address__saves_the_view' => sub {
    ports('?q=192.0.2.1&f=&c_mac=on&mac_format=IEEE&age_num=6&age_unit=weeks');

    like saved_view(), qr/(?:^|&)age_num=6(?:&|$)/, 'the chosen number is saved';
    like saved_view(), qr/(?:^|&)c_mac=on(?:&|$)/, 'and the ticked column';
};

subtest 'ports__form_address_with_every_box_unticked__turns_them_all_off' => sub {
    my $s = ports('?q=192.0.2.1&f=&mac_format=IEEE&age_num=3&age_unit=months')->{sidebar};

    is_deeply [ grep { m/^[cnp]_/ and defined $s->{$_} } sort keys %$s ], [],
      'no column or property is left on';
};

subtest 'ports__form_address_with_added_columns_unticked__is_still_a_form' => sub {
    my $form = '?q=192.0.2.1&f=&c_mac=on&mac_format=Cisco&age_num=6&age_unit=weeks';

    my %ticks = (
      'both unticked' => '',
      'the custom field unticked' => '&xt_rack=on',
      'the plugin column unticked' => '&socket=on',
    );
    foreach my $case (sort keys %ticks) {
        my $s = ports($form . $ticks{$case})->{sidebar};
        is $s->{c_port}, undef, "$case: an unticked column is off";
        is $s->{socket}, ($ticks{$case} =~ m/socket/ ? 'on' : undef), "$case: the custom field";
        is $s->{xt_rack}, ($ticks{$case} =~ m/xt_rack/ ? 'on' : undef), "$case: the plugin column";
        like saved_view(), qr/(?:^|&)age_num=6(?:&|$)/, "$case: the view is saved";
    }
};

subtest 'ports__link_naming_an_added_column__keeps_the_rest' => sub {
    my $s = ports('?q=192.0.2.1&socket=on')->{sidebar};

    is $s->{socket}, 'on', 'the custom field the link names is on';
    is $s->{xt_rack}, 'on', 'the plugin column keeps its default';
    is $s->{c_port}, 'checked', 'and so does the Port column';
    is $s->{age_num}, 3, 'and free if down for';
    is saved_view(), undef, 'and nothing is saved';
};

subtest 'ports__column_with_another_default__is_not_expected_of_a_form' => sub {
    # a column is known by its label, whatever its default
    local setting('sidebar_defaults')->{'device_ports'}->{'c_mac'} = { label => 'Port MAC', default => 1 };
    my $s = ports('?q=192.0.2.1&f=&mac_format=IEEE&age_num=6&age_unit=weeks')->{sidebar};

    is $s->{c_mac}, undef, 'the column reads as unticked';
    is $s->{c_port}, undef, 'and so does one left as shipped';
};

subtest 'ports__link_with_firstsearch__still_ignores_the_address' => sub {
    my $s = ports('?q=192.0.2.1&firstsearch=on&c_mac=on')->{sidebar};

    is $s->{c_mac}, undef, 'firstsearch keeps every default, as the navbar expects';
    is $s->{c_port}, 'checked', 'including the columns on by default';
};

subtest 'ports__port_state_in_the_address__is_what_the_sidebar_chooses' => sub {
    is_deeply ports('?q=192.0.2.1&port_state=free')->{port_state}, ['free'],
      'one state named is the one chosen';
    is_deeply ports('?q=192.0.2.1&port_state=up&port_state=free')->{port_state},
      ['free', 'up'], 'several states named are those chosen';
    is_deeply ports('?q=192.0.2.1')->{port_state}, [],
      'none named leaves the template to choose every state';
};

# what the template does with the token, rendered as xt/40 renders it
sub chosen_states {
    my ($html, $error) = render_template('sidebar/device/ports.tt', shift);
    die $error if $error;
    my ($select) = $html =~ m{<select id="nd_port-state-select"(.*?)</select>}s;
    return [ $select =~ m{<option selected="selected" value="(\w+)"}g ];
}

subtest 'ports_sidebar__port_states_named__are_the_ones_chosen' => sub {
    is_deeply chosen_states({ port_state_lkp => { free => 1 } }), ['free'],
      'only the named state is chosen';
    is_deeply chosen_states({ port_state_lkp => {} }), [qw/up free down shut/],
      'none named chooses every state, as before';
    is_deeply chosen_states({}), [qw/up free down shut/],
      'and so does a render without the token';
};

subtest 'checkbox_only_sidebar__address_with_no_options__reads_as_a_form' => sub {
    # recorded rather than wanted, as in xt/61: with no select, radio or text
    # field to tell by, a link and a form with every box unticked look alike
    my $s = probe('search/port', '?q=Gi1/0/1')->{sidebar};

    is $s->{partial}, undef, 'a box on by default reads as unticked';
    is $s->{ethernet}, undef, 'and the other';
};

done_testing;
