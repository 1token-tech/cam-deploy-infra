# cam-deploy-infra

## New Ubuntu 24.04 servers

`infra.sh` bootstraps a clean Ubuntu 24.04 host (amd64 or arm64) with systemd.
Use a deployment account with sudo. Run the script from a reviewed checkout
or save the [standalone installer](https://raw.githubusercontent.com/1token-tech/cam-deploy-infra/main/infra.sh)
and inspect the downloaded version before running it.

**Test candidate only.** The pinned `containerd.io` 2.4.3 is affected by
[GHSA-mg9q-2m7w-vv47](https://github.com/containerd/containerd/security/advisories/GHSA-mg9q-2m7w-vv47)
and [GHSA-pg7v-24wh-2qrv](https://github.com/containerd/containerd/security/advisories/GHSA-pg7v-24wh-2qrv).
Use an isolated test VM and trusted images. Before production rollout, pin a
patched package from [Docker's Noble stable repository](https://download.docker.com/linux/ubuntu/dists/noble/pool/stable/)
(2.4.4 or a later fixed 2.4 release), update the test fixture and repeat the VM test.

```bash
bash infra.sh
```

The script checks for installed runtimes, Docker state and configuration before
changing packages. If it finds an existing installation, stop and plan an
in-place upgrade separately. Preserve its storage backend and data directories.
Never remove existing state to bypass this check.

The installer downloads the exact package set, writes the daemon configuration
before the first start, and holds all six packages. It uses Docker CE, CLI and
rootless extras 29.10.2, Buildx 0.39.1 and Compose 5.8.1. It enables the
containerd image store (`overlayfs`) with JSON log rotation and provides a
`docker-compose` wrapper. It also configures VM writeback, chrony when absent,
and Bash and Docker group membership for the invoking non-root account.
Log in again for group membership to take effect. Only use a trusted account
because [Docker group access grants root-level privileges](https://docs.docker.com/engine/install/linux-postinstall/).

## Verify without reinstalling

Run this command after installation, after CAM deployment and after a test reboot.

```bash
bash infra.sh --check
```

It checks the package versions and holds, daemon configuration syntax, service
state, local server version, storage driver, data root, log driver and plugins.
A byte-level difference from the bootstrap configuration produces a warning.
Check the effective storage and log settings if a later deployment rewrites
`/etc/docker/daemon.json`. The check does not change the file or restart services.

For a new release, run the [test suite](tests/README.md), then verify on a
disposable Noble VM. Exercise a trusted image pull, container restart, volume
persistence, both Compose commands and the CAM deployment clients.
Docker Engine 29.10 defaults to a [minimum API version of 1.40](https://docs.docker.com/reference/api/engine/#api-version-matrix). Keep the
original container and volume for the reboot check. Existing-host upgrades
need separate recovery tests for each storage backend.
