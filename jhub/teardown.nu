#!/usr/bin/env nu

source ./env.nu

def --wrapped run-cmd [dry_run: bool, cmd: string, ...args: string] {
  let preview = ([$cmd ...$args] | str join " ")
  if $dry_run {
    print $"[ DRY RUN ] ($preview)"
    return
  }

  print $"[ RUN ] ($preview)"
  let result = (^$cmd ...$args | complete)
  if $result.exit_code != 0 {
    error make {msg: $"($preview) failed with exit code ($result.exit_code): ($result.stderr | str trim)"}
  }
  $result.stdout
}

def report-pv-volumes [dry_run: bool, ids: list] {
  let volumes = (run-cmd $dry_run openstack volume list -f json -c ID)
  if $dry_run { return }

  let matches = ($volumes | from json | where {|volume| $volume.ID in $ids })
  if ($matches | is-empty) {
    print "[ INFO ] No matching PV-backed volumes"
  } else {
    for volume in $matches {
      print $"[ INFO ] PV-backed volume: ($volume.ID)"
    }
  }
}

def main [
  cluster: string
  --magnum-cluster: string # Magnum cluster name or UUID. Defaults to the configured cluster name.
  --extra-a-records: string # Comma-separated DNS labels in the configured zone.
  --dry-run
  --delete-home-volume
  --i-understand-this-deletes-cluster
  --timeout: duration = 30min # Cluster deletion wait timeout.
] {
  let configured_cluster = $env.jupyterhub.cluster.name

  if $cluster != $configured_cluster {
    print $"[ ERROR ] Refusing to teardown cluster '($cluster)': env.nu is configured for '($configured_cluster)'"
    exit 1
  }

  if ((not $dry_run) and (not $i_understand_this_deletes_cluster)) {
    print "[ ERROR ] Refusing to teardown cluster without --i-understand-this-deletes-cluster"
    exit 1
  }

  let zone = $env.jupyterhub.zone
  let extra_labels = if $extra_a_records == null {
    []
  } else {
    $extra_a_records | split row "," | str trim | uniq
  }

  for label in $extra_labels {
    if $label !~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' {
      error make {msg: $"Invalid DNS label in --extra-a-records: '($label)'"}
    }
  }

  let extra_fqdns = ($extra_labels
    | where {|label| $label != $cluster }
    | each {|label| $"($label).($zone)" })
  let dns_records = ([$"($cluster).($zone)"] | append $extra_fqdns)
  let values_nfs = $env.jupyterhub.shared_volume.values_path
  let home_volume_id = (open $values_nfs | get openstack?.volumeId?)
  let magnum_cluster = ($magnum_cluster | default $configured_cluster)

  let magnum_target = if $dry_run {
    $magnum_cluster
  } else {
    let magnum = (run-cmd false openstack coe cluster show $magnum_cluster -f json -c uuid -c api_address | from json)
    let kube_api = (run-cmd false kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' | str trim)

    if ($kube_api | is-empty) or ($kube_api != $magnum.api_address) {
      error make {msg: $"Kubernetes endpoint '($kube_api)' does not match Magnum cluster '($magnum_cluster)' endpoint '($magnum.api_address)'"}
    }

    $magnum.uuid
  }

  let extra_dns_targets = if $dry_run or ($extra_fqdns | is-empty) {
    $extra_fqdns
  } else {
    let a_records = (run-cmd false openstack recordset list $zone --type A -f json | from json)
    $extra_fqdns | each {|fqdn|
      let matches = ($a_records | where name == $fqdn)
      if ($matches | length) != 1 {
        error make {msg: $"Expected one A record for '($fqdn)' in '($zone)'"}
      }
      $matches.0.id
    }
  }

  def wait-for-cluster-delete [cluster: string, dry_run: bool, timeout: duration] {
    if $dry_run {
      print $"[ DRY RUN ] wait until cluster is deleted: ($cluster)"
      return
    }

    let start = date now

    print $"[ INFO ] Waiting for cluster deletion for ($cluster) with timeout ($timeout)"

    while ((date now) - $start) < $timeout {
      let r = (^openstack coe cluster show $cluster -f value -c status | complete)

      if $r.exit_code != 0 {
        if ($r.stderr | str contains "could not be found (HTTP 404)") {
          print $"[ INFO ] Cluster no longer found: ($cluster)"
          return
        }
        error make {msg: $"Could not check Magnum cluster '($cluster)': ($r.stderr | str trim)"}
      }

      let status = ($r.stdout | str trim)
      print $"[ INFO ] Cluster status: ($status)"

      if $status == "DELETE_FAILED" {
        print $"[ ERROR ] Cluster deletion failed: ($cluster)"
        exit 1
      }

      sleep 30sec
    }

    print $"[ ERROR ] Timed out waiting for cluster deletion: ($cluster)"
    exit 1
  }

  print $"[ INFO ] Configured cluster: ($cluster)"
  print $"[ INFO ] Magnum target: ($magnum_target)"
  for fqdn in $dns_records {
    print $"[ INFO ] DNS record: ($fqdn)"
  }

  let inventory = (run-cmd $dry_run kubectl get pv -o json)
  let pv_ids = if $dry_run {
    []
  } else {
    ($inventory | from json | get items | each {|pv|
      if $pv.spec.csi?.driver? == "cinder.csi.openstack.org" {
        $pv.spec.csi.volumeHandle
      } else if $pv.spec.cinder? != null {
        $pv.spec.cinder.volumeID
      }
    } | uniq)
  }
  report-pv-volumes $dry_run $pv_ids

  run-cmd $dry_run openstack coe cluster delete $magnum_target
  wait-for-cluster-delete $magnum_target $dry_run $timeout

  print $"[ INFO ] Checking for remaining PV-backed volumes after deletion of ($cluster)"
  report-pv-volumes $dry_run $pv_ids

  for target in ([$dns_records.0] | append $extra_dns_targets) {
    run-cmd $dry_run openstack recordset delete $zone $target
  }

  if $home_volume_id != null {
    if $delete_home_volume {
      run-cmd $dry_run openstack volume delete $home_volume_id
    } else {
      print $"[ WARN ] Preserving home NFS volume: ($home_volume_id)"
      print $"[ INFO ] Delete manually with: openstack volume delete ($home_volume_id)"
    }
  }

  print $"[ INFO ] Teardown complete/requested for cluster: ($cluster)"
}
