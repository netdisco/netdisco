#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;
use lib 'xt/lib';
use Test::Netdisco::Snapshot 'render_template';

# A report page loads its content by submitting its sidebar form, so an option
# in the address reaches the report only through the field of that name. Three
# fields read another parameter, or none: Device in Module Inventory, Remote ID
# and Remote Type in Nodes Discovered. A reload or a shared link dropped them.

sub sidebar {
    my ($report, $stash) = @_;
    my ($html, $error) = render_template("sidebar/report/$report.tt",
      { to_daterange => sub { '' }, %$stash });
    die $error if $error;
    return $html;
}

# the text and hidden fields, by name; the date range is rendered by its own
# template, which xt/67 covers
my %FIELDS = (
  ipinventory     => [qw/subnet/],
  moduleinventory => [qw/device description name type model serial/],
  nodesdiscovered => [qw/q remote_id remote_type/],
  portlog         => [qw/q f/],
  portmultinodes  => [qw/vlan/],
  subnets         => [qw/subnet/],
);

foreach my $report (sort keys %FIELDS) {
    subtest "${report}__options_in_the_address__fill_their_own_fields" => sub {
        my @names = @{ $FIELDS{$report} };
        my $html = sidebar($report, { params => { map {($_ => qq{"$_" <b>})} @names } });

        foreach my $name (@names) {
            my ($input) = $html =~ m{(<input[^>]*\bname="$name"[^>]*>)}s;
            like $input, qr{\bvalue="&quot;$name&quot; &lt;b&gt;"}, "$name holds what was sent as $name";
        }
    };
}

# A custom report's option may have a default, which is for an address that does
# not name the option. One that was cleared is in the address with no value, and
# the default came back in its place on a reload, as it did in place of a 0.
sub custom_option {
    my ($config, %params) = @_;
    my $html = sidebar('generic_report', { params => \%params,
      report => { rconfig => { bind_params => [ { param => 'since', %$config } ] } } });
    my ($value) = $html =~ m{<input[^>]*\bname="since" value="([^"]*)"}s;
    return $value;
}

subtest 'customreport__option_with_a_default__has_it_only_until_the_form_is_sent' => sub {
    my $config = { default => '2 months' };
    is custom_option($config), '2 months', 'not in the address';
    is custom_option($config, other => 'x'), '2 months', 'nor in one that names another option';
    is custom_option($config, since => ''), '', 'cleared';
    is custom_option($config, since => '1 "day" <b>'), '1 &quot;day&quot; &lt;b&gt;', 'changed';
    is custom_option({ default => 1, type => 'number' }, since => 0), '0', 'set to 0';
};

subtest 'customreport__option_with_no_default__is_empty_until_set' => sub {
    is custom_option({}), '', 'not in the address';
    is custom_option({}, since => ''), '', 'cleared';
    is custom_option({}, since => '1 day'), '1 day', 'changed';
};

# Remote Type is a text field and a list under one name, so the address holds
# one value or several, and the text field sends an empty one when unused.
sub remote_type {
    my ($sent, @listed) = @_;
    my $html = sidebar('nodesdiscovered', {
      params => { defined $sent ? (remote_type => $sent) : () },
      type_list => (scalar @listed ? \@listed : [ undef, '', 'AP: one', 'Cisco <7960>', 'Polycom' ]),
    });
    my ($text) = $html =~ m{<input[^>]*\bname="remote_type" value="([^"]*)"}s;
    my @chosen = $html =~ m{<option selected="selected">([^<]*)</option>}g;
    return { text => $text, chosen => \@chosen };
}

subtest 'nodesdiscovered__remote_type__goes_back_to_the_field_it_fits' => sub {
    is_deeply remote_type(undef), { text => '', chosen => [] },
      'nothing sent';
    is_deeply remote_type(''), { text => '', chosen => [] },
      'an empty text field is not the empty type';
    is_deeply remote_type('Polycom'), { text => '', chosen => ['Polycom'] },
      'a listed type is chosen in the list only';
    is_deeply remote_type('poly'), { text => 'poly', chosen => [] },
      'any other is in the text field only';
    is_deeply remote_type(['poly', 'AP: one']), { text => 'poly', chosen => ['AP: one'] },
      'one of each';
    is_deeply remote_type(['', 'AP: one', 'Cisco <7960>']),
      { text => '', chosen => ['AP: one', 'Cisco &lt;7960&gt;'] },
      'several listed types are all chosen';
};

# an LLDP neighbor may describe itself over several lines, and a browser sends
# the text of an option with each run of whitespace as one space
subtest 'nodesdiscovered__remote_type_over_two_lines__is_still_chosen' => sub {
    my @listed = ("Cisco IOS\r\nVersion 15 ", 'Other');
    is_deeply remote_type(['', 'Cisco IOS Version 15', 'Other'], @listed),
      { text => '', chosen => \@listed }, 'chosen from what the browser sends';
};

done_testing;
