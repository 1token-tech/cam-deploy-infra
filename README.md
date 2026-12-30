# cam-deploy-infra

## New Ubuntu 24.04 servers

`infra.sh` is for first-time setup on a fresh Ubuntu 24.04 host (amd64 or arm64)
with systemd. Use a separate upgrade procedure for existing Docker hosts.
Use a deployment account with sudo. Run the script from a reviewed checkout
or save the [standalone installer](https://raw.githubusercontent.com/1token-tech/cam-deploy-infra/main/infra.sh)
and inspect the downloaded version before running it.

**Test candidate only.** The pinned `containerd.io` 2.4.3 is affected by
[GHSA-mg9q-2m7w-vv47](https://github.com/containerd/containerd/security/advisories/GHSA-mg9q-2m7w-vv47),
[GHSA-pg7v-24wh-2qrv](https://github.com/containerd/containerd/security/advisories/GHSA-pg7v-24wh-2qrv)
and [GHSA-f8w3-6xjc-xvf6](https://github.com/containerd/containerd/security/advisories/GHSA-f8w3-6xjc-xvf6).
Use an isolated test VM, pull only trusted images from trusted registries and
avoid restoring untrusted checkpoints. Before production rollout, pin a
patched package from [Docker's Noble stable repository](https://download.docker.com/linux/ubuntu/dists/noble/pool/stable/)
(2.4.4 or a later fixed 2.4 release), update the test fixture and repeat the VM test.
Hosts set up with this script require an explicit upgrade because APT holds
the installed versions.

```bash
bash infra.sh
```

Rerun the same script to finish setup after an interruption. If APT reports
an interrupted dpkg transaction, follow its recovery instructions first.
APT skips matching packages. Reruns keep existing configuration files and
leave a running Docker daemon up.

The script installs and holds Docker CE, CLI and rootless extras 29.10.2,
containerd.io 2.4.3, Buildx 0.39.1 and Compose 5.8.1. Before Docker first starts,
it configures the classic `overlay2` storage driver and JSON log rotation.
It skips writing `daemon.json` if Docker or the file already exists. Verification
fails if Docker reports another driver, such as Docker 29's default `overlayfs`.
The script does not migrate images or containers.

It also sets up the `docker-compose` wrapper, VM writeback, Bash and Docker
group membership. If chrony is absent, the script adds the AWS time source
before installing chrony. If startup fails, the script exits with an error.
Rerunning it retries startup without restarting an active service. Preinstalled
chrony is left alone.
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
persistence, both Compose commands and the CAM deployment clients. Rerun
`bash infra.sh` and confirm the container start time and daemon configuration
stay unchanged.
Docker Engine 29.10 defaults to a [minimum API version of 1.40](https://docs.docker.com/reference/api/engine/#api-version-matrix). Keep the
original container and volume for the reboot check.
