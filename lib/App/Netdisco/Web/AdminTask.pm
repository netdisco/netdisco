package App::Netdisco::Web::AdminTask;

use Dancer ':syntax';
use Dancer::Plugin::Ajax;
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use NetAddr::IP qw/:rfc3021 :lower/;
use Socket qw/inet_pton AF_INET AF_INET6/;
use App::Netdisco::JobQueue 'jq_insert';
use App::Netdisco::Backend::Job;
use App::Netdisco::Util::JobAction 'action_is_refused';
use App::Netdisco::Util::Web qw/job_client_address logged_client_address/;

sub add_job {
    my ($action, $device, $extra, $port) = @_;

    # a false return is how every caller already reports a job not queued
    return if action_is_refused($action);

    my $refusal = App::Netdisco::Backend::Job->refused_overrides({
      action => $action, port => $port, extra => $extra });
    send_error($refusal, 403) if $refusal;

    my $net = NetAddr::IP->new($device);
    return if
      ($device and (!$net or $net->num == 0 or $net->addr eq '0.0.0.0'));
    return if
      (($action eq 'discover' or $action eq 'pingsweep') and $device and
        (($net->version == 6 and $net->masklen != 128)
         or ($net->version == 4 and $net->masklen < 22)));

    my @hostlist = $device ? ($net->hostenum) : (undef);
    @hostlist = ($device) if $action eq 'pingsweep';

    my $happy = jq_insert([map {{
      action => $action,
      ($_     ? (device => ($action eq 'pingsweep' ? $_ : $_->addr)) : ()),
      (length($port // '') ? (port => $port) : ()), # a port can be named 0
      ($extra ? (extra  => $extra)   : ()),
      username => session('logged_in_user'),
      userip => job_client_address(),
    }} @hostlist]);

    foreach my $h (@hostlist) {
        next unless defined $h;
        my $msg = ($happy ? "Queued job to $action device \%s"
                          : "Failed to queue job to $action device \%s");

        schema(vars->{'tenant'})->resultset('UserLog')->create({
          username => session('logged_in_user'),
          userip => logged_client_address(),
          event => (sprintf $msg, ($action eq 'pingsweep' ? $h : $h->addr)),
          details => ($extra || 'no user log supplied'),
        });
    }

    return $happy;
}

# a job requested by a non-admin user may only be aimed at one device which is
# already in the inventory
sub nonadmin_job_target {
    my $device = shift;
    my $addr = single_address($device) or return undef;

    return schema(vars->{'tenant'})->resultset('Device')
      ->search({ip => $addr})->count ? $addr : undef;
}

sub single_address {
    my $device = shift;
    return undef unless defined $device and length $device;

    # a name is resolved again when the job is queued, and may resolve then to
    # an address other than the one checked here
    my ($host) = split m{/}, $device, 2;
    return undef unless inet_pton(AF_INET, $host) or inet_pton(AF_INET6, $host);

    my $net = NetAddr::IP->new($device) or return undef;
    return undef
      if ($net->version == 4 ? $net->masklen != 32 : $net->masklen != 128);

    return $net->addr;
}

# the HTTP status that refuses a job of a non-admin user, or undef: 409 if the
# same one is waiting, and 429 at the limit
sub nonadmin_job_refusal {
    my ($action, $device) = @_;
    return undef if user_has_role('admin');

    my $jobs = schema(vars->{'tenant'})->resultset('Admin');
    my %waiting = (status => 'queued', 'me.backend' => undef);
    # (an admin may have sent one with options, which is not the same job)
    my $same = $jobs->search({ %waiting, action => $action, device => single_address($device),
      username => { '!=' => undef }, port => undef, subaction => undef });

    # one that was tried and put off does not stand in the way of a new request
    my @put_off = $same->search({ -exists => \[
      '(SELECT 1 FROM device_skip ds WHERE ds.device = me.device AND ds.last_defer >= me.entered)' ]
    })->get_column('job')->all;
    return 409 if $same->count > @put_off;

    my $limit = setting('nonadmin_job_limit');
    return 429 if $limit and $limit <= $jobs->search({ %waiting,
      username => session('logged_in_user'), action => { -in => setting('nonadmin_actions') },
      (@put_off ? (job => { -not_in => \@put_off }) : ()) })->count;

    # only now, as a refused request must not cost anyone their job
    $jobs->search({ status => 'queued', backend => undef, job => { -in => \@put_off } })
      ->update({ status => 'info', log => 'duplicate of a newer request' }) if @put_off;
    return undef;
}

foreach my $action (@{ setting('job_prio')->{high} },
                    @{ setting('job_prio')->{normal} }) {

    next if $action and $action =~ m/^hook::/; # skip hooks

    ajax "/ajax/control/admin/$action" => require_role admin => sub {
        add_job($action, param('device'), param('extra'), param('port'))
          or send_error('Bad device', 400);
    };

    post "/admin/$action" => require_role admin => sub {
        add_job($action, param('device'), param('extra'), param('port'))
          ? redirect uri_for('/admin/jobqueue')->path
          : redirect uri_for('/')->path;
    };
}

if (setting('enable_nonadmin_actions')) {
    # the backend merges a job's extra and port into its own running
    # configuration, so only an admin may send them
    foreach my $action (@{ setting('nonadmin_actions') }) {
        ajax "/ajax/control/nonadmin/$action" => sub {
            send_error('Bad device', 400)
              unless nonadmin_job_target(param('device'));
            my $refusal = nonadmin_job_refusal($action, param('device'));
            send_error('The same job is waiting, or too many of yours are', $refusal)
              if $refusal;
            add_job($action, param('device'))
              or send_error('Bad device', 400);
        };
        post "/nonadmin/$action" => sub {
            return redirect uri_for('/device', {tab => 'details', q => param('device')})
              unless nonadmin_job_target(param('device'))
                     and not nonadmin_job_refusal($action, param('device'));
            add_job($action, param('device'));
            redirect uri_for('/device', {tab => 'details', q => param('device')});
        };
    }
}

post "/admin/discodevs" => require_role admin => sub {
    add_job((param('action') || 'discover'), param('device'), (param('timeout') || param('extra')), param('port'))
      ? redirect uri_for('/admin/jobqueue')->path
      : redirect uri_for('/')->path;
};

ajax qr{/ajax/control/admin/(?:\w+/)?renumber} => require_role admin => sub {
    send_error('Missing device', 400) unless param('device');
    send_error('Missing new IP', 400) unless param('newip');

    my $device = NetAddr::IP->new(param('device'));
    send_error('Bad device', 400)
      if ! $device or $device->addr eq '0.0.0.0';

    my $newip = NetAddr::IP->new(param('newip'));
    send_error('Bad new IP', 400)
      if ! $newip or $newip->addr eq '0.0.0.0';

    my $happy = jq_insert([{
      action => 'renumber',
      device => $device->addr,
      extra  => $newip->addr,
      username => session('logged_in_user'),
      userip => job_client_address(),
    }]);

    my $msg = ($happy ? 'Queued job to renumber device %s to %s'
                      : 'Failed to queue job to renumber device %s to %s');

    schema(vars->{'tenant'})->resultset('UserLog')->create({
      username => session('logged_in_user'),
      userip => logged_client_address(),
      event => (sprintf $msg, $device->addr, $newip->addr),
    });

    return $happy;
};

ajax "/ajax/control/admin/snapshot_req" => require_role admin => sub {
    my $device = NetAddr::IP->new(param('device'));
    send_error('Bad device', 400)
      if ! $device or $device->addr eq '0.0.0.0';

    # will store for download, and for browsing only if loadmibs has been run
    add_job('snapshot', $device->addr) or send_error('Bad device', 400);
};

get "/ajax/content/admin/snapshot_get" => require_role admin => sub {
    my $device = NetAddr::IP->new(param('device'));
    send_error('Bad device', 400)
      if ! $device or $device->addr eq '0.0.0.0';

    my @rows = schema(vars->{'tenant'})->resultset('DeviceBrowser')
                                       ->search({
                                          ip => $device->addr,
                                          -bool => \q{ jsonb_typeof(value) = 'array' },
                                       })->hri->all;

    send_error('No snapshot', 400)
      if 0 == scalar @rows;

    my @snmpwalk = ();
    foreach my $row (@rows) {
        $row->{value} = (@{ from_json($row->{value}) })[0];
        if (ref {} eq ref $row->{value}) {
            foreach my $k (keys %{ $row->{value} }) {
                push @snmpwalk, [($row->{oid} .'.'. $k), $row->{value}->{$k}];
            }
        }
        else {
            push @snmpwalk, [$row->{oid}, $row->{value}];
        }
    }

    # .1.3.6.1.2.1.25.5.1.1.1.38441 = INTEGER: 40
    my $content = join "\n",
      map {sprintf '%s = BASE64: %s', $_->[0], $_->[1]} @snmpwalk;
    $content .= "\n";

    send_file( \$content, content_type => 'text/plain', filename => ($device->addr .'-snapshot.txt') );
};

ajax "/ajax/control/admin/snapshot_del" => require_role setting('defanged_admin') => sub {
    my $device = NetAddr::IP->new(param('device'));
    send_error('Bad device', 400)
      if ! $device or $device->addr eq '0.0.0.0';

    schema(vars->{'tenant'})->resultset('DeviceBrowser')->search({ip => $device->addr})->delete;
};

true;
