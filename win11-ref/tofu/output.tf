output "instance_name" {
  value = incus_instance.win11.name
}

output "remote" {
  value = var.incus_remote
}

output "project" {
  value = var.incus_project
}

output "storage_pool" {
  value = var.storage_pool
}

output "network" {
  value = var.network
}

output "install_media_volume" {
  value = var.install_media_volume
}

output "implementation_tag" {
  value = var.implementation_tag
}

output "console_command" {
  description = "Graphical console. Add `incus restart --force --console=vga` instead to catch the 'Press any key to boot from CD' prompt."
  value       = "incus console ${var.incus_remote}:${incus_instance.win11.name} --type=vga"
}

output "install_media_attached" {
  value = var.attach_install_media
}

output "agent_media_attached" {
  value = var.attach_agent_media
}

output "clean_install_snapshot" {
  value = var.clean_install_snapshot
}

output "ipv4_address" {
  description = "Empty until Windows (and its network driver) is running and has a DHCP lease."
  value       = incus_instance.win11.ipv4_address
}
