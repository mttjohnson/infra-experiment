# OpenTofu

Creates the `win11-ref` VM. It needs the Incus CLI configured with a remote for
the target host (the provider uses the CLI's remotes and client certificate),
and the install ISO volume imported (../PREPARE-INSTALL-MEDIA.md).

```bash
tofu --version            # 1.11.2 (see .opentofu-version; tenv picks it up)
tofu init
../scripts/preflight.sh   # versions, host, media, smoke test, fmt/validate/plan
tofu apply
../scripts/verify-apply.sh --expect-boot=cdrom
```

Phase switches live in `variables.auto.tfvars` (see ../README.md "Phases"):

| Phase | `attach_install_media` | `attach_agent_media` | `clean_install_snapshot` |
|---|---|---|---|
| Install | `true` | `false` | `false` |
| Agent / day to day | `false` | `true` | `false` |
| After validation | `false` | `true` | `true` |

Media changes apply live to the running VM. `tofu destroy` removes the VM and
its snapshot, never the ISO volume.
