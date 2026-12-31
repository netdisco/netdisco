#!/usr/bin/env perl

# Escaping is off while a CSV template renders, and on for the next page, also when
# the CSV template fails.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use Dancer::Test;
use File::Slurper 'write_text';
use File::Temp;

setting('no_auth' => 1);
config->{logger} = 'null';

my $views = File::Temp->newdir;
write_text("$views/xt_name.tt", '[% name %]');
write_text("$views/xt_broken.tt", '[% THROW xt "broken" %]');
unshift @{ engine('template')->config->{INCLUDE_PATH} }, "$views";

sub as_csv { header('Content-Type' => 'text/comma-separated-values') }
my @args = ({ name => '<b>&' }, { layout => undef });
get '/xt/broken-csv' => sub { as_csv(); return template 'xt_broken', @args };
get '/xt/csv'        => sub { as_csv(); return template 'xt_name', @args };
get '/xt/page'       => sub { return template 'xt_name', @args };

# ahead of the not-found route, which matches everything
my $routes = Dancer::App->current->registry->routes->{'get'};
unshift @$routes, splice(@$routes, -3);

is dancer_response(GET => '/xt/page')->content, '&lt;b&gt;&amp;', 'page__is_escaped';
is dancer_response(GET => '/xt/csv')->content, '<b>&', 'csv__is_not_escaped';
is dancer_response(GET => '/xt/page')->content, '&lt;b&gt;&amp;', 'page__after_csv__is_escaped';
isnt dancer_response(GET => '/xt/broken-csv')->status, 200, 'csv__broken_template__fails';
is dancer_response(GET => '/xt/page')->content, '&lt;b&gt;&amp;', 'page__after_broken_csv__is_escaped';

done_testing;
