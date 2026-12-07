# Windows 11 VM on Incus.
#
# Ownership boundary: tofu owns the instance (and the optional snapshot) and
# nothing else. The install ISO volume belongs to the operator who imported it
# (PREPARE-INSTALL-MEDIA.md); it is only *read* through a data source, so
# `tofu destroy` can never remove it.

# --- Inputs that must already exist -----------------------------------------

# The prepared install media. Looked up only while it is attached, so the
# configuration keeps planning after the media has been detached (or archived
# and deleted by its owner). A missing volume fails `tofu plan` with Incus's
# "not found" error, before anything is created.
data "incus_storage_volume" "install_media" {
  count = var.attach_install_media ? 1 : 0

  name         = var.install_media_volume
  type         = "custom"
  storage_pool = var.storage_pool
  project      = var.incus_project
  remote       = var.incus_remote

  lifecycle {
    postcondition {
      condition     = self.content_type == "iso"
      error_message = "Storage volume ${var.storage_pool}/${var.install_media_volume} exists but is not an ISO volume (content_type=${self.content_type}). Re-import it with `incus storage volume import ... --type=iso` (PREPARE-INSTALL-MEDIA.md step 13)."
    }
  }
}

# The network the NIC joins must be managed and hand out IPv4 by DHCP.
data "incus_network" "dhcp" {
  name    = var.network
  project = var.incus_project
  remote  = var.incus_remote

  lifecycle {
    postcondition {
      condition = (
        self.managed &&
        lookup(self.config, "ipv4.address", "none") != "none" &&
        lookup(self.config, "ipv4.dhcp", "true") != "false"
      )
      error_message = "Network ${var.network} must be a managed network with an IPv4 subnet and ipv4.dhcp not set to false."
    }
  }
}

# --- The VM ------------------------------------------------------------------

resource "incus_instance" "win11" {
  name    = var.instance_name
  type    = "virtual-machine"
  project = var.incus_project
  remote  = var.incus_remote

  # No `image`: an empty VM; the OS comes from the install ISO.
  # No profiles: every device is declared here, so this instance never depends
  # on (or needs changes to) the host's `default` profile.
  profiles = []

  # Created stopped so terraform_data.first_start can set image.os (and an
  # optional pinned volatile.uuid) *before* the first boot, then start it.
  # After that, power state belongs to the operator/scripts, not tofu.
  running = false

  # Deliberately no `wait_for`: nothing inside the VM (no agent, no DHCP client)
  # runs until a human installs Windows.

  # image.os and volatile.uuid are NOT here: provider 1.2.1 rejects any config
  # key starting with "image." or "volatile.", and Incus rejects image.* keys
  # in profiles. Both are set by scripts/first-start.sh; the provider treats
  # those prefixes as computed, so they cause no drift.
  config = {
    "limits.cpu"          = var.vcpu
    "limits.memory"       = var.memory
    "security.secureboot" = true
    "user.managed-by"     = var.implementation_tag
  }

  device {
    name = "root"
    type = "disk"
    properties = {
      path = "/"
      pool = var.storage_pool
      size = var.root_disk_size
    }
  }

  # Software TPM 2.0 (swtpm); required by Windows 11 setup.
  device {
    name = "vtpm"
    type = "tpm"
    properties = {
      path = "/dev/tpm0"
    }
  }

  device {
    name = "eth0"
    type = "nic"
    properties = {
      network = data.incus_network.dhcp.name
    }
  }

  # Install media. Boot handling (README "Boot handling"): no boot.priority, so
  # it sorts *below* the root disk (whose implicit priority is 1). While the
  # root disk is empty the firmware falls through to this CD; once Windows has
  # written its boot loader, every reboot boots the disk, so setup can never
  # loop back into the installer. `boot.priority=skip` is NOT used: on Incus
  # 7.7 a skipped disk collides on bootindex 0 and the VM fails to start.
  dynamic "device" {
    for_each = var.attach_install_media ? [data.incus_storage_volume.install_media[0].name] : []
    content {
      name = "install"
      type = "disk"
      properties = {
        pool   = var.storage_pool
        source = device.value
      }
    }
  }

  # Incus agent installer and config, presented to the guest as a CD.
  # Default boot priority (0) is below the root disk, so it never boots.
  dynamic "device" {
    for_each = var.attach_agent_media ? ["agent:config"] : []
    content {
      name = "agent"
      type = "disk"
      properties = {
        source = device.value
      }
    }
  }

  lifecycle {
    ignore_changes = [running]

    # Optional prod setting: protect the activated instance from accidental
    # replacement (a rebuild gets a new SMBIOS UUID and needs reactivation).
    # prevent_destroy = true
  }
}

# Pre-first-boot settings the provider cannot manage, then the first start.
# Idempotent: re-running it on an existing instance only re-checks image.os/image.release.
resource "terraform_data" "first_start" {
  triggers_replace = [incus_instance.win11.name, var.image_os, var.image_release, var.pinned_uuid]

  provisioner "local-exec" {
    command = "${path.module}/../scripts/first-start.sh"
    environment = {
      FS_REMOTE        = var.incus_remote
      FS_PROJECT       = var.incus_project
      FS_NAME          = incus_instance.win11.name
      FS_TAG           = var.implementation_tag
      FS_IMAGE_OS      = var.image_os
      FS_IMAGE_RELEASE = var.image_release
      FS_PINNED_UUID   = var.pinned_uuid == null ? "" : var.pinned_uuid
    }
  }
}

# Created after scripts/verify-windows.sh passes (Phase 5).
resource "incus_instance_snapshot" "clean_install" {
  count = var.clean_install_snapshot ? 1 : 0

  name     = "clean-install"
  instance = incus_instance.win11.name
  stateful = false
  project  = var.incus_project
  remote   = var.incus_remote
}
