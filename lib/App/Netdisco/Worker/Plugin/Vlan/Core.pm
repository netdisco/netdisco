package App::Netdisco::Worker::Plugin::Vlan::Core;

use Dancer ':syntax';
use App::Netdisco::Worker::Plugin;
use aliased 'App::Netdisco::Worker::Status';

use App::Netdisco::Transport::SNMP;
use App::Netdisco::Util::Port ':all';

register_worker({ phase => 'early', driver => 'snmp' }, sub {
  my ($job, $workerconf) = @_;
  my ($device, $pn) = map {$job->$_} qw/device port/;

  # snmp connect using rw community
  my $snmp = App::Netdisco::Transport::SNMP->writer_for($device)
    or return Status->defer("failed to connect to $device to update vlan/pvid");

  vars->{'iid'} = get_iid($snmp, vars->{'port'})
    or return Status->error("Failed to get port ID for [$pn] from $device");

  return Status->info("Vlan set can continue.");
});

register_worker({ phase => 'main', driver => 'snmp' }, sub {
  my ($job, $workerconf) = @_;
  return unless defined vars->{'iid'};

  # SNMP::Info cannot tell an access port from a trunk (#172, #1218), so both
  # are set. On Cisco the pvid is the trunk native VLAN and is taken on access
  # ports too; most other classes refuse set_i_pvid and make the whole change
  # in set_i_vlan. So only the vlan result is the job's result, but a pvid
  # that did change is left changed, and the operator needs to know that.
  # RapidCity and Extreme set the pvid but have no i_pvid to confirm it with.
  my ($pvid, $pvid_accepted) = _action($job, 'pvid');
  debug sprintf 'vlan: pvid set on %s: %s', $job->device, $pvid->log;

  my ($vlan) = _action($job, 'vlan');
  if ($pvid_accepted and $vlan->status eq 'error') {
      $vlan->log( sprintf '%s (the pvid on %s was set to [%s] first, %s)',
        $vlan->log, $job->device, $job->extra,
        ($pvid->is_ok ? 'and stays set' : 'but that could not be confirmed') );
  }
  return $vlan;
});

# returns the Status, and true if the device accepted the set
sub _action {
  my ($job, $slot) = @_;
  my ($device, $pn, $data) = map {$job->$_} qw/device port extra/;

  my $getter = "i_${slot}";
  my $setter = "set_i_${slot}";

  # snmp connect using rw community
  my $snmp = App::Netdisco::Transport::SNMP->writer_for($device)
    or return Status->defer("failed to connect to $device to update $slot");

  my $rv = $snmp->$setter($data, vars->{'iid'});

  if (!defined $rv) {
      return Status->error(sprintf 'Failed to set [%s] %s to [%s] on %s: %s',
                    $pn, $slot, $data, $device, ($snmp->error || ''));
  }

  # confirm the set happened
  $snmp->clear_cache;
  my $state = ($snmp->$getter(vars->{'iid'}) || '');
  if (ref {} ne ref $state or $state->{ vars->{'iid'} } ne $data) {
      return (Status->error("Verify of [$pn] $slot failed on $device"), 1);
  }

  # update netdisco DB
  vars->{'port'}->update({$slot => $data});

  return (Status->done("Updated [$pn] $slot on [$device] to [$data]"), 1);
}

true;
