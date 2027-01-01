#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;

# Three queries are built from request parameters for every page: the my_query
# token, the links to the pages with a sidebar, and the cookie which keeps the
# Ports options. Each was built with one query_param() call for each name. Each
# of those calls parses and writes the whole query again, and encodes any text
# which is not ASCII again too.
#
# The cost is asserted as a count of calls into URI rather than as a time, so
# that a slow or busy machine cannot fail the test. The encoding is asserted
# with only a few values, because the old loops doubled the length of the query
# with each one.
#
# The login page is what is rendered here because it needs no user, and so no
# database. Loading the app does try one, for the session key, and carries on
# without it. The stub keeps that from reaching a developer's own database.

BEGIN {
    $ENV{DANCER_ENVIRONMENT} = 'testing';

    require DBI;
    no warnings 'redefine';
    *DBI::connect = sub { die "this test runs without a database\n" };
}

use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Util::Web 'add_query_params';
use Dancer qw/:syntax :tests/;
use Dancer::Test;
use URI ();
use URI::_query ();
use URI::QueryParam ();

my $query_form_calls = 0;
{
    my $original = \&URI::_query::query_form;
    no warnings 'redefine';
    *URI::_query::query_form = sub { ++$query_form_calls; goto &$original };
}

my %token;

# registered after the hooks under test, so it sees the tokens they left
hook 'before_template' => sub {
    my $tokens = shift;
    %token = map {($_ => $tokens->{$_})} qw/my_query device_ports/;
};

# The test helper of Dancer does not read the Cookie header, so do that first.
sub render_login_page {
    my ($address, $cookie_header) = @_;

    Dancer::SharedData->request( Dancer::Request->new_for_request(
      GET => '/', undef, undef, undef, { HTTP_COOKIE => $cookie_header }) );
    Dancer::Cookies->init;

    %token = ();
    $query_form_calls = 0;
    my $r = dancer_response(GET => $address);
    like $r->content, qr/nd_login-form/, 'the login page was rendered';
    return $query_form_calls;
}

sub ports_cookie { return Dancer::Cookies->cookies->{'nd_ports-form'} }

# Sorted, because the pairs follow hash order.
sub pairs { return [ sort split m/&/, shift ] }

# The login route is a regular expression, for which Dancer adds a splat
# parameter that no request sent.
sub my_query_pairs { return [ grep { !m/^splat=/ } @{ pairs($token{my_query}) } ] }

# Most of the Ports options have no value in these requests.
sub pairs_with_value { return [ grep { m/=/ } @{ pairs(shift) } ] }

sub ports_link_query { return $token{device_ports} =~ s/^[^?]*\?//r }

sub decoded { my $text = shift; utf8::decode($text); return $text }

subtest 'add_query_params__ascii_values__leave_what_query_param_would' => sub {
    my %params_for = (
        'values'                     => [ a => 1, b => 'x y', c => '&=%+;' ],
        'an empty value'             => [ a => '', b => undef ],
        'a repeated name'            => [ a => [2, 1, 2], b => ['', undef] ],
        'a name with no values'      => [ a => 1, b => [], c => 2 ],
        'no value after the first'   => [ a => 1, b => undef, c => undef ],
        'no value before the first'  => [ a => undef, b => undef, c => 1, d => undef ],
        'no value at all'            => [ a => undef, b => undef ],
        'nothing after a lone name'  => [ a => undef, b => [] ],
        'no names'                   => [],
    );

    foreach my $address ('/report/x', '/device?tab=ports') {
        foreach my $case (sort keys %params_for) {
            my @params = @{ $params_for{$case} };
            my ($got, $expected) = map { URI->new($address) } 1 .. 2;

            add_query_params($got, @params);
            while (my ($name, $value) = splice @params, 0, 2) {
                $expected->query_param($name => $value);
            }

            is "$got", "$expected", "$address with $case";
        }
    }
};

subtest 'add_query_params__text_and_octets__encodes_each_once' => sub {
    my $uri = URI->new('/device?tab=ports');
    add_query_params($uri,
        text       => decoded("caf\xC3\xA9"),
        octets     => "caf\xC3\xA9",
        "\xC3\xA9" => decoded('ascii'),
        repeated   => [ decoded("\xC3\xA9"), "\xC3\xA9" ],
    );

    is $uri->query, 'tab=ports&text=caf%C3%A9&octets=caf%C3%A9'
      .'&%C3%A9=ascii&repeated=%C3%A9&repeated=%C3%A9',
      'whichever of them it is joined to';
};

subtest 'my_query__request_with_parameters__repeats_them' => sub {
    render_login_page('/login?tab=netmap&q=a%26b%3Dc+d&empty=&return_url=%2Finventory');

    is_deeply my_query_pairs(), [ 'empty=', 'q=a%26b%3Dc+d', 'tab=netmap' ],
      'all but return_url, with the reserved characters escaped';
};

subtest 'my_query__repeated_parameter__keeps_each_value_in_order' => sub {
    render_login_page('/login?hgroup=two&hgroup=one');

    like $token{my_query}, qr/(?:^|&)hgroup=two&hgroup=one(?:&|$)/,
      'one pair for each value';
};

subtest 'my_query__non_ascii_values__are_encoded_once' => sub {
    render_login_page('/login?q=caf%C3%A9&lgroup=Z%C3%BCrich&colorby=speed');

    is_deeply my_query_pairs(),
      [ 'colorby=speed', 'lgroup=Z%C3%BCrich', 'q=caf%C3%A9' ],
      'whatever other parameters come with them';
};

subtest 'my_query__request_without_parameters__has_none_to_repeat' => sub {
    render_login_page('/login');

    is_deeply my_query_pairs(), [], 'the return_url that AuthN fills in is left out too';
};

subtest 'my_query__many_parameters__takes_no_more_calls_than_few' => sub {
    my ($calls_for_few, $calls_for_many) = map {
        render_login_page('/login?'. join '&', map {"p$_=$_"} 1 .. $_)
    } (5, 500);

    is scalar @{ my_query_pairs() }, 500, 'all of the parameters are there';
    cmp_ok $calls_for_few, '>', 0, 'the calls are being counted';
    is $calls_for_many, $calls_for_few,
      'the number of calls does not depend on the number of parameters';
};

my $ports_options = 'c_port=%C3%A9&c_name=Z%C3%BCrich&c_mac=%C3%A9'
  .'&age_num=&age_unit=days&mac_format=one&mac_format=two';
my @ports_pairs = ('age_num=', 'age_unit=days', 'c_mac=%C3%A9', 'c_name=Z%C3%BCrich',
  'c_port=%C3%A9', 'mac_format=one', 'mac_format=two');

subtest 'ports_link__options_in_request__repeats_them_encoded_once' => sub {
    render_login_page("/device?tab=ports&f=&$ports_options");

    is_deeply pairs_with_value(ports_link_query()), [ @ports_pairs, 'tab=ports' ],
      'each value is there as it was sent';

    my %named = map {; s/=.*//r => 1 } @{ pairs(ports_link_query()) };
    is_deeply [ sort keys %named ],
      [ sort 'tab', grep { !m/^(?:invert|partial)$/ } keys %{ setting('sidebar_defaults')->{device_ports} } ],
      'an option without a value is there by name, all but "Not" and "Partial Match"';
};

subtest 'ports_cookie__options_in_request__keeps_them_encoded_once' => sub {
    render_login_page("/device?tab=ports&f=&$ports_options");

    is_deeply pairs_with_value(ports_cookie()->value), \@ports_pairs,
      'each value is there as it was sent';
};

subtest 'ports_cookie__sent_back__gives_the_link_the_same_options' => sub {
    render_login_page("/device?tab=ports&f=&$ports_options");
    my $cookie_header = ports_cookie()->to_header =~ s/;.*//r;

    render_login_page('/login', $cookie_header);

    is_deeply pairs_with_value(ports_link_query()), [ @ports_pairs, 'tab=ports' ],
      'and they are still encoded once';
};

subtest 'ports_link_and_cookie__many_options__take_no_more_calls_than_few' => sub {
    my $options = setting('sidebar_defaults')->{device_ports};
    my $calls_for_few = render_login_page('/device?tab=ports&f=&age_num=3&age_unit=months&mac_format=IEEE&c_port=on');

    my @added = map {"c_xt$_"} 1 .. 100;
    $options->{$_} = { default => undef } for @added;
    my $calls_for_many = render_login_page(
      '/device?tab=ports&f=&age_num=3&age_unit=months&mac_format=IEEE&c_port=on&'. join '&', map {"$_=on"} @added);
    delete @{$options}{@added};

    is scalar(grep { m/^c_xt/ } @{ pairs_with_value(ports_link_query()) }), 100,
      'all of the options are in the link';
    is scalar(grep { m/^c_xt/ } @{ pairs_with_value(ports_cookie()->value) }), 100,
      'all of the options are in the cookie';
    is $calls_for_many, $calls_for_few,
      'the number of calls does not depend on the number of options';
};

done_testing;
