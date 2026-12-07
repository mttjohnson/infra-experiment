# Configure the Incus provider.
#
# No remote block and no credentials here: the provider reads the remotes and
# client certificate from the Incus CLI config of whoever runs tofu
# (~/.config/incus/config.yml, client.crt, client.key). So `var.incus_remote`
# must name a remote that already exists in `incus remote list`.
provider "incus" {
  default_remote = var.incus_remote
}
