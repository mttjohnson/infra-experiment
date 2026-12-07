terraform {
  required_version = "1.11.2" # Also specified in .opentofu-version file for tenv use

  required_providers {
    incus = {
      source = "lxc/incus"
      # Pinned exactly (not ~>) because this implementation relies on verified
      # provider behaviour: empty-VM creation (no image), the incus_storage_volume
      # data source, and image.os being kept in state when set explicitly.
      # scripts/preflight.sh fails if .terraform.lock.hcl resolves anything else.
      version = "1.2.1" # https://search.opentofu.org/provider/lxc/incus/v1.2.1
    }
  }
}
