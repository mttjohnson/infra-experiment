variable "implementation_tag" {
  type        = string
  description = "Value of user.managed-by on every Incus object this implementation owns. Scripts check it before any delete."
  default     = "agent-win11-ref"
}

# --- Target ---------------------------------------------------------------

variable "incus_remote" {
  type        = string
  description = "Incus remote (from `incus remote list`) of the target host."
}

variable "incus_project" {
  type        = string
  description = "Incus project on the target host."
  default     = "default"
}

variable "storage_pool" {
  type        = string
  description = "Storage pool for the root disk. The install ISO volume must be in this pool too."
}

variable "network" {
  type        = string
  description = "Managed Incus network that hands out IPv4 addresses by DHCP."
}

# --- Instance -------------------------------------------------------------

variable "instance_name" {
  type    = string
  default = "win11-ref"
}

variable "vcpu" {
  type    = number
  default = 4
}

variable "memory" {
  type    = string
  default = "8GiB"
}

variable "root_disk_size" {
  type    = string
  default = "100GiB"
}

variable "image_os" {
  type        = string
  description = "image.os config key, set by scripts/first-start.sh before the first boot. Incus applies Windows-specific VM handling when this starts with \"Windows\"."
  default     = "Windows 11"

  validation {
    condition     = startswith(var.image_os, "Windows")
    error_message = "image_os must start with \"Windows\" so Incus treats the guest as Windows."
  }
}

variable "pinned_uuid" {
  type        = string
  description = <<-EOT
    Optional. Sets volatile.uuid (the SMBIOS UUID Windows activation is tied to)
    before the first boot (via scripts/first-start.sh), so a destroy/apply
    rebuild keeps the same identity. Leave null for test instances. See
    INSTALL-WINDOWS.md "Licensing and activation".
  EOT
  default     = null
}

# --- Media (see README "Boot handling") ------------------------------------

variable "install_media_volume" {
  type        = string
  description = "Custom ISO volume holding the prepared Windows media (the hand-off contract with PREPARE-INSTALL-MEDIA.md). Tofu only references it; it never owns it."
  default     = "win11-24h2-install"
}

variable "attach_install_media" {
  type        = bool
  description = "Attach the install ISO. Set to false after Windows is installed; Incus hot-removes it from the running VM."
  default     = true
}

variable "attach_agent_media" {
  type        = bool
  description = "Attach the agent:config drive (Incus agent installer + config for the guest). Set to true after Windows is installed."
  default     = false
}

variable "clean_install_snapshot" {
  type        = bool
  description = "Create the `clean-install` snapshot. Set to true only after scripts/verify-windows.sh passes."
  default     = false
}
