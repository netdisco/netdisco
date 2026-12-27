package App::Netdisco::Web::Metrics;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;

use App::Netdisco::Util::Permission qw/acl_matches_only permitted_by_acl/;
use App::Netdisco::Util::Web
  qw/trusted_client_address warn_forwarded_address_ignored/;
use POSIX 'floor';
use Try::Tiny;

sub _header {
  my ($name, $help) = @_;
  return sprintf("# HELP %s %s\n# TYPE %s gauge\n", $name, $help, $name);
}

# The exposition format's three escapes; the backslash goes first so the
# other two are not escaped again.
sub _label_value {
  my $value = shift // '';
  $value =~ s/\\/\\\\/g;
  $value =~ s/"/\\"/g;
  $value =~ s/\n/\\n/g;
  return $value;
}

sub _sample {
  my ($name, $value, %labels) = @_;
  my $label_str = '';
  if (%labels) {
    $label_str = '{'. join(',',
      map { sprintf '%s="%s"', $_, _label_value($labels{$_}) } sort keys %labels) .'}';
  }
  return sprintf("%s%s %s\n", $name, $label_str, $value // 0);
}

if (my $metrics_path = setting('metrics_path')) {

sub metrics_allow_list {
  my $allow = setting('metrics_allow');
  return grep { defined and length } (ref $allow eq ref [] ? @$allow : $allow);
}

warning 'metrics_path is set, but metrics requests are refused until'
      . ' metrics_allow or metrics_token is set too'
  unless metrics_allow_list() or setting('metrics_token');

get $metrics_path => sub {
  my @allow = metrics_allow_list();
  unless (@allow or setting('metrics_token')) {
    status 403;
    return 'Forbidden';
  }

  # Optional IP range restriction
  if (@allow) {
    my $remote = trusted_client_address();
    unless (acl_matches_only($remote, \@allow)) {
      warn_forwarded_address_ignored('metrics_allow');
      status 403;
      return 'Forbidden';
    }
  }

  # Optional bearer token auth
  my $token = setting('metrics_token');
  if ($token) {
    my $auth = request->header('Authorization') // '';
    unless ($auth eq "Bearer $token") {
      status 401;
      header 'WWW-Authenticate' => 'Bearer realm="netdisco metrics"';
      return 'Unauthorized';
    }
  }

  content_type 'text/plain; version=0.0.4; charset=utf-8';

  my @tenants = ('netdisco');
  if (my $tdbs = setting('tenant_databases')) {
    push @tenants, map { $_->{'tag'} } @$tdbs;
  }

  my $output = '';

  # -- Statistics metrics (one row per tenant) -------------------------------
  my @stat_metrics = (
    [ netdisco_devices        => 'device_count',        'Total number of discovered devices' ],
    [ netdisco_device_ips     => 'device_ip_count',     'Total number of device IP addresses' ],
    [ netdisco_device_links   => 'device_link_count',   'Total number of layer2 links between devices' ],
    [ netdisco_device_ports   => 'device_port_count',   'Total number of device ports' ],
    [ netdisco_device_ports_up => 'device_port_up_count','Total number of device ports with up/up status' ],
    [ netdisco_ip_table       => 'ip_table_count',      'Total number of IP table entries' ],
    [ netdisco_ip_active      => 'ip_active_count',     'Total number of active IP entries' ],
    [ netdisco_nodes          => 'node_table_count',    'Total number of node entries' ],
    [ netdisco_nodes_active   => 'node_active_count',   'Total number of active nodes' ],
    [ netdisco_phones         => 'phone_count',         'Total number of discovered VoIP phones' ],
    [ netdisco_waps           => 'wap_count',           'Total number of discovered wireless access points' ],
  );

  foreach my $m (@stat_metrics) {
    my ($metric, $col, $help) = @$m;
    $output .= _header($metric, $help);
    foreach my $tenant (@tenants) {
      my $stats = try {
        schema($tenant)->resultset('Statistics')
          ->search(undef, { order_by => { -desc => 'day' }, rows => 1 })->first;
      };
      next unless $stats;
      $output .= _sample($metric, $stats->$col // 0, tenant => $tenant);
    }
    $output .= "\n";
  }

  # Age of latest statistics row in seconds
  $output .= _header('netdisco_stats_age_seconds', 'Age of the latest statistics snapshot in seconds');
  foreach my $tenant (@tenants) {
    my $age = try {
      schema($tenant)->resultset('Statistics')->search(undef, {
        select => [ \"extract(epoch FROM (now() - max(day)::timestamp))" ],
        as     => ['age'],
      })->first->get_column('age');
    };
    next unless defined $age;
    $output .= _sample('netdisco_stats_age_seconds', floor($age), tenant => $tenant);
  }
  $output .= "\n";

  # -- Backend / worker health -----------------------------------------------
  $output .= _header('netdisco_backends', 'Number of active backend instances');
  $output .= _header('netdisco_workers',  'Total number of worker slots across all backends');

  my $backends_output = '';
  my $workers_output  = '';
  foreach my $tenant (@tenants) {
    my @backends = try {
      schema($tenant)->resultset('DeviceSkip')
        ->search({ device => '255.255.255.255' })->hri->all;
    } catch { () };
    my $tot_workers = 0;
    $tot_workers += $_->{deferrals} for @backends;
    $backends_output .= _sample('netdisco_backends', scalar @backends, tenant => $tenant);
    $workers_output  .= _sample('netdisco_workers',  $tot_workers,     tenant => $tenant);
  }
  $output .= $backends_output . "\n";
  $output .= $workers_output  . "\n";

  # -- Job queue metrics (live, per tenant) ----------------------------------

  # Counts by status
  $output .= _header('netdisco_jobs', 'Number of jobs in the queue by status');
  foreach my $tenant (@tenants) {
    my $rs = try { schema($tenant)->resultset('Admin') } or next;
    foreach my $st (qw/queued done error/) {
      my $count = try { $rs->search({ status => $st })->count } catch { 0 };
      $output .= _sample('netdisco_jobs', $count, tenant => $tenant, status => $st);
    }
  }
  $output .= "\n";

  # Running and stale jobs
  $output .= _header('netdisco_jobs_running', 'Number of jobs currently running');
  foreach my $tenant (@tenants) {
    my $rs = try { schema($tenant)->resultset('Admin') } or next;
    my $running = try {
      $rs->search({ status => 'queued', backend => { '!=' => undef } })->count;
    } catch { 0 };
    $output .= _sample('netdisco_jobs_running', $running, tenant => $tenant);
  }
  $output .= "\n";

  $output .= _header('netdisco_jobs_stale', 'Number of stale jobs (running longer than jobs_stale_after)');
  foreach my $tenant (@tenants) {
    my $rs = try { schema($tenant)->resultset('Admin') } or next;
    my $stale = try {
      $rs->search({
        status  => 'queued',
        backend => { '!=' => undef },
        started => \[ q/<= (LOCALTIMESTAMP - ?::interval)/, setting('jobs_stale_after') ],
      })->count;
    } catch { 0 };
    $output .= _sample('netdisco_jobs_stale', $stale, tenant => $tenant);
  }
  $output .= "\n";

  # Counts by action+status
  $output .= _header('netdisco_jobs_by_action', 'Number of jobs grouped by action and status');
  foreach my $tenant (@tenants) {
    my $rs = try { schema($tenant)->resultset('Admin') } or next;
    my @by_action = try {
      $rs->search(undef, {
        select   => ['action', 'status', { count => '*', -as => 'cnt' }],
        as       => [qw/action status cnt/],
        group_by => [qw/action status/],
      })->hri->all;
    } catch { () };
    foreach my $row (@by_action) {
      $output .= _sample('netdisco_jobs_by_action', $row->{cnt},
        tenant => $tenant, action => $row->{action}, status => $row->{status});
    }
  }
  $output .= "\n";

  # Average duration of completed jobs by action
  $output .= _header('netdisco_job_duration_seconds', 'Average duration of completed jobs by action in seconds');
  foreach my $tenant (@tenants) {
    my $rs = try { schema($tenant)->resultset('Admin') } or next;
    my @durations = try {
      $rs->search(
        { status => 'done', started => { '!=' => undef }, finished => { '!=' => undef } },
        {
          select   => ['action',
            { avg => \"extract(epoch FROM (finished - started))", -as => 'avg_duration' }],
          as       => [qw/action avg_duration/],
          group_by => ['action'],
        }
      )->hri->all;
    } catch { () };
    foreach my $row (@durations) {
      next unless defined $row->{avg_duration};
      $output .= _sample('netdisco_job_duration_seconds',
        sprintf('%.3f', $row->{avg_duration}),
        tenant => $tenant, action => $row->{action});
    }
  }
  $output .= "\n";

  # -- Device inventory metrics ----------------------------------------------

  $output .= _header('netdisco_devices_by_vendor', 'Number of devices grouped by vendor');
  foreach my $tenant (@tenants) {
    my @rows = try {
      schema($tenant)->resultset('Device')->search(undef, {
        select   => [ 'vendor', { count => '*', -as => 'cnt' } ],
        as       => [qw/vendor cnt/],
        group_by => ['vendor'],
      })->hri->all;
    } catch { () };
    foreach my $row (@rows) {
      my $vendor = $row->{vendor} // 'unknown';
      $output .= _sample('netdisco_devices_by_vendor', $row->{cnt},
        tenant => $tenant, vendor => $vendor);
    }
  }
  $output .= "\n";

  $output .= _header('netdisco_devices_by_os', 'Number of devices grouped by OS version');
  foreach my $tenant (@tenants) {
    my @rows = try {
      schema($tenant)->resultset('Device')->search(undef, {
        select   => [ 'os', { count => '*', -as => 'cnt' } ],
        as       => [qw/os cnt/],
        group_by => ['os'],
      })->hri->all;
    } catch { () };
    foreach my $row (@rows) {
      my $os = $row->{os} // 'unknown';
      $output .= _sample('netdisco_devices_by_os', $row->{cnt},
        tenant => $tenant, os => $os);
    }
  }
  $output .= "\n";

  # -- Stale discovery (devices not polled recently) ------------------------
  foreach my $action (
    [ netdisco_devices_discover_stale => 'last_discover' => 'Number of devices not discovered in the last 24 hours' ],
    [ netdisco_devices_macsuck_stale  => 'last_macsuck'  => 'Number of devices not macsucked in the last 24 hours'  ],
    [ netdisco_devices_arpnip_stale   => 'last_arpnip'   => 'Number of devices not arpniped in the last 24 hours'   ],
  ) {
    my ($metric, $col, $help) = @$action;
    $output .= _header($metric, $help);
    foreach my $tenant (@tenants) {
      my $count = try {
        schema($tenant)->resultset('Device')->search({
          -or => [
            $col => undef,
            $col => { '<' => \q|(now() - interval '24 hours')| },
          ],
        })->count;
      } catch { 0 };
      $output .= _sample($metric, $count, tenant => $tenant);
    }
    $output .= "\n";
  }

  # -- Live MAC and ARP counts -----------------------------------------------
  $output .= _header('netdisco_mac_entries', 'Live count of MAC address entries in the node table');
  foreach my $tenant (@tenants) {
    my $count = try { schema($tenant)->resultset('Node')->count } catch { 0 };
    $output .= _sample('netdisco_mac_entries', $count, tenant => $tenant);
  }
  $output .= "\n";

  $output .= _header('netdisco_arp_entries', 'Live count of ARP entries in the node_ip table');
  foreach my $tenant (@tenants) {
    my $count = try { schema($tenant)->resultset('NodeIp')->count } catch { 0 };
    $output .= _sample('netdisco_arp_entries', $count, tenant => $tenant);
  }
  $output .= "\n";

  # -- Slow devices (top 20 per tenant, bounded cardinality) -----------------
  $output .= _header('netdisco_slow_device_duration_seconds',
    'Duration of last completed job for the 20 slowest devices by action (discover/macsuck/arpnip)');
  foreach my $tenant (@tenants) {
    my @rows = try {
      schema($tenant)->resultset('Virtual::SlowDevices')->search(undef)->hri->all;
    } catch { () };
    foreach my $row (@rows) {
      next unless defined $row->{device} and defined $row->{elapsed};
      # elapsed is a PG interval string like "00:00:45.2" - convert to seconds
      my $secs = 0;
      if ($row->{elapsed} =~ m/(\d+):(\d+):(\d+(?:\.\d+)?)/) {
        $secs = $1 * 3600 + $2 * 60 + $3;
      }
      $output .= _sample('netdisco_slow_device_duration_seconds',
        sprintf('%.3f', $secs),
        tenant => $tenant, device => $row->{device}, action => $row->{action});
    }
  }
  $output .= "\n";

  # -- Which devices get per-device series ----------------------------------
  # metrics_per_device_no and _only, so a large site can keep the per-device
  # series to the devices it alerts on. Matched against the device row, so an
  # entry can name a property (vendor, model, ...) as well as an address; the
  # rows are only read when one of the two is set.
  my $device_acl = { no => setting('metrics_per_device_no'),
                     only => setting('metrics_per_device_only') };
  my $device_acl_set = grep { ref $_ eq ref [] ? scalar @$_ : length($_ // '') }
                            values %$device_acl;
  my %device_permitted;
  my $device_ok = sub {
    my ($tenant, $ip) = @_;
    return 1 unless $device_acl_set;
    $device_permitted{$tenant} //= { map { ($_->ip => 1) }
      grep { permitted_by_acl($_, $device_acl) }
      try { schema($tenant)->resultset('Device')->all } catch { () } };
    return $device_permitted{$tenant}{$ip};
  };

  # -- Last job per device (optional) ----------------------------------------
  # One series per device and action, so off by default. The job queue only
  # keeps expire_jobs days and can be cleared by hand; scraping this keeps
  # each device's job history in the metrics store instead.
  if (setting('metrics_job_duration_per_device')) {
    my $actions = setting('metrics_job_duration_actions');
    $actions = [qw/discover macsuck arpnip/]
      unless ref $actions eq ref [] and scalar @$actions;

    my %rows;
    foreach my $tenant (@tenants) {
      $rows{$tenant} = [ try {
        schema($tenant)->resultset('Virtual::DeviceLastJobs')
          ->search({ action => { -in => $actions } })->hri->all;
      } catch { () } ];
    }

    foreach my $m (
      [ netdisco_device_last_job_timestamp_seconds => 'started_epoch',
        'Unix time the most recent finished job started, per device and action' ],
      [ netdisco_device_last_job_duration_seconds => 'duration',
        'Duration in seconds of the most recent finished job, per device and action' ],
    ) {
      my ($metric, $col, $help) = @$m;
      $output .= _header($metric, $help);
      foreach my $tenant (@tenants) {
        foreach my $row (@{ $rows{$tenant} }) {
          next unless defined $row->{$col}
            and $device_ok->($tenant, $row->{device});
          $output .= _sample($metric, $row->{$col}, tenant => $tenant,
            device => $row->{device}, action => $row->{action},
            status => ($row->{status} // ''));
        }
      }
      $output .= "\n";
    }
  }

  # -- Per-device counts (optional) ------------------------------------------
  # Each is one series per device, so each is off by default. Next to job
  # durations they explain them: a macsuck that takes longer as the device
  # learns more MACs is load, one that takes longer at the same count is not.
  #
  # Every device gets a sample, 0 when there is nothing to count: a device
  # that loses its last neighbor reads 0 rather than dropping out of the
  # metric, so an alert on 0 fires. A tenant whose query fails gets none.
  my %device_ips;
  my $per_device = sub {
    my ($metric, $help, $rs_name, $cond, $col, $count) = @_;
    $output .= _header($metric, $help);
    foreach my $tenant (@tenants) {
      my $rows = try {
        [ schema($tenant)->resultset($rs_name)->search($cond, {
          select   => [ "me.$col", { count => $count, -as => 'cnt' } ],
          as       => [qw/device cnt/],
          group_by => [ "me.$col" ],
        })->hri->all ];
      } catch { undef };
      next unless $rows;
      $device_ips{$tenant} //= [ try {
        schema($tenant)->resultset('Device')->get_column('ip')->all
      } catch { () } ];
      my %cnt = map { ($_ => 0) } @{ $device_ips{$tenant} };
      $cnt{ $_->{device} } = $_->{cnt} for @$rows;
      $output .= _sample($metric, $cnt{$_}, tenant => $tenant, device => $_)
        for grep { $device_ok->($tenant, $_) } sort keys %cnt;
    }
    $output .= "\n";
  };

  if (setting('metrics_ports_per_device')) {
    foreach my $m (
      [ netdisco_device_ports_total => {},
        'Number of ports on this device' ],
      [ netdisco_device_ports_oper_up => { up => 'up' },
        'Number of ports on this device that are operationally up' ],
      # a port with no status is counted as not up, so up and down add up
      # to the total
      [ netdisco_device_ports_oper_down => { up => [ { '!=' => 'up' }, undef ] },
        'Number of ports on this device that are not operationally up' ],
      [ netdisco_device_ports_admin_down => { up_admin => [ { '!=' => 'up' }, undef ] },
        'Number of ports on this device that are not administratively up' ],
    ) {
      $per_device->($m->[0], $m->[2], 'DevicePort', $m->[1], 'ip', '*');
    }
  }

  if (setting('metrics_macs_per_device')) {
    $per_device->('netdisco_device_macs',
      'Number of active MAC address entries on the ports of this device',
      'Node', { active => 1 }, 'switch', '*');
  }

  if (setting('metrics_neighbors_per_device')) {
    $per_device->('netdisco_device_neighbors',
      'Number of distinct CDP/LLDP neighbors seen by this device',
      'DevicePort', { remote_ip => { '!=' => undef } },
      'ip', { distinct => 'me.remote_ip' });
  }

  if (setting('metrics_vlans_per_device')) {
    $per_device->('netdisco_device_vlans',
      'Number of VLANs on this device',
      'DeviceVlan', {}, 'ip', '*');
  }

  # -- SNMP connect failures (DeviceSkip table) ------------------------------
  $output .= _header('netdisco_snmp_failures_devices',
    'Number of devices with at least one SNMP connect failure');
  foreach my $tenant (@tenants) {
    my $count = try {
      schema($tenant)->resultset('DeviceSkip')->search({
        deferrals => { '>' => 0 },
        device    => { '!=' => '255.255.255.255' },
      })->count;
    } catch { 0 };
    $output .= _sample('netdisco_snmp_failures_devices', $count, tenant => $tenant);
  }
  $output .= "\n";

  # -- Duplicate devices (same query as the Duplicate Devices admin task) ----
  $output .= _header('netdisco_duplicate_devices',
    'Number of devices sharing a serial number with another device');
  foreach my $tenant (@tenants) {
    my $count = try {
      schema($tenant)->resultset('Device')->search({
        serial => { '-in' => schema($tenant)->resultset('Device')->search({
            '-and' => [serial => { '!=', undef }, serial => { '!=', '' }],
          }, {
            group_by => ['serial'],
            having => \'count(*) > 1',
            columns => 'serial',
          })->as_query
        },
      })->count;
    } catch { 0 };
    $output .= _sample('netdisco_duplicate_devices', $count, tenant => $tenant);
  }
  $output .= "\n";

  $output .= _header('netdisco_snmp_failures_by_device',
    'Number of SNMP connect failures per device and backend (top 50 by failure count)');
  foreach my $tenant (@tenants) {
    my @rows = try {
      schema($tenant)->resultset('DeviceSkip')->search({
        deferrals => { '>' => 0 },
        device    => { '!=' => '255.255.255.255' },
      }, {
        order_by => { -desc => 'deferrals' },
        rows     => 50,
      })->hri->all;
    } catch { () };
    foreach my $row (@rows) {
      $output .= _sample('netdisco_snmp_failures_by_device', $row->{deferrals},
        tenant => $tenant, device => $row->{device}, backend => $row->{backend});
    }
  }
  $output .= "\n";

  return $output;
};
}

true;
