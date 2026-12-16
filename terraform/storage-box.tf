# The only Hetzner resource left (2026-11-27): the k3s-server, its network,
# firewall and SSH key were deleted when the cluster moved fully on-prem
# (context-hub#35). The Storage Box holds the only offsite copy of all
# backups: the offsite-backup CronJob writes the restic repository
# restic-homelab here every night (context-hub#36).
#
# The cluster logs in with the main account's SSH key (nothing else is on
# the box). That key can delete files but not ZFS snapshots, which only the
# Hetzner console/API can manage, so the snapshots protect the backup
# history against a compromised cluster (context-hub#105).
#
# The local state is out of date: the snapshot plan and WebDAV below were
# set by hand in the Hetzner console on 2026-12-16; this file only mirrors
# them. Moving the box to OpenTofu (homelab/tofu) with an import is
# context-hub#108.

# WICHTIG: ssh_keys können nach der Erstellung nicht per API geändert werden.
# Änderungen erzwingen Resource-Replacement (= Datenverlust!).
# Keys nur über Hetzner Cloud Console ändern.
# lifecycle.ignore_changes verhindert versehentlichen Replacement durch Terraform.

resource "hcloud_storage_box" "main" {
  name             = "homelab-storage"
  storage_box_type = "bx11"
  location         = var.storage_location
  password         = var.storage_box_password

  # Was hcloud_ssh_key.default (deleted with the server). ssh_keys are in
  # ignore_changes anyway, so this only matters for a re-creation.
  ssh_keys = [file(pathexpand(var.ssh_public_key_path))]

  labels = {
    managed = "terraform"
    purpose = "nextcloud-and-backups"
  }

  access_settings = {
    reachable_externally = true # Nextcloud Pod + Restic brauchen externen Zugriff
    samba_enabled        = false
    ssh_enabled          = true  # primär: Nextcloud External Storage + Restic/Velero
    webdav_enabled       = false # nothing uses it; was reachable from outside with a password
    zfs_enabled          = true  # kostenlose ZFS Point-in-Time Snapshots
  }

  # Daily, after the offsite backup (04:30, a few minutes): at most one day
  # of backups lost if the repository is deleted, and 10 days to notice
  # (healthchecks.io reports a missing or broken offsite backup the next
  # morning). Older states are in the restic repository itself.
  # day_of_week omitted = every day (1 = Monday ... 7 = Sunday); the 0 that
  # was here meant one snapshot per week.
  snapshot_plan = {
    max_snapshots = 10
    minute        = 0
    hour          = 5
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [ssh_keys]
  }
}
