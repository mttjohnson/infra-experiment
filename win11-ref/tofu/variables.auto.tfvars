# Discovered target environment. See ../docs/ENVIRONMENT.md for how each value
# was found. Everything not set here uses the default in variables.tf.

incus_remote  = "tauro"
incus_project = "default"
storage_pool  = "local"       # zfs
network       = "internalbr0" # managed bridge, ipv4.dhcp default (true), NAT

# --- Phase switches (README "Phases") ---------------------------------------
# Phase 2 (install):   attach_install_media = true,  attach_agent_media = false
# Phase 4 (agent):     attach_install_media = false, attach_agent_media = true
# Phase 5 (validated): clean_install_snapshot = true
attach_install_media   = true
attach_agent_media     = false
clean_install_snapshot = false
