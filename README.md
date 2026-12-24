# uos-docker

[UniFi OS Server](https://help.ui.com/hc/en-us/articles/34210126298775) as a Docker image, rebuilt
automatically when Ubiquiti releases a new version.

> UniFi OS Server is proprietary Ubiquiti software; this repo only contains the tooling around it.

## How it is built

Ubiquiti does not publish a Docker image, only an installer. Three pieces turn it into one:

1. **`uosserver` (base)**, `.github/workflows/uosserver.yml`. For the version in `uos-version.env`
   the workflow downloads the installer for each architecture (checksum verified), runs it on a
   native runner (amd64 and arm64), exports the `uosserver` image the installer loads into
   podman, and publishes `ghcr.io/<owner>/uosserver:<version>` as a multi-arch image. Skipped
   when that tag already exists.
2. **`uosserver-assets`**, `.github/workflows/assets.yml`. The files Ubiquiti's installer copies
   into the container when upgrading UniFi OS 5 to 6 (`uof-updater`, its dpkg status and
   keyring), taken from the installer pinned in `migration-assets.env`.
3. **`uos-docker` (this image)**, `Dockerfile`. A thin layer on the base that makes it run under
   Docker. `docker-entrypoint.sh` does only what Ubiquiti's host installer would otherwise do
   (system UUID, platform, directories on bind mounts, the 5 to 6 data move, `UOS_SYSTEM_IP`,
   a user-provided TLS certificate via `import-cert.sh`), then hands over to **Ubiquiti's own
   entrypoint** (`/root/uos-entrypoint.sh`), which runs their per-release upgrade migrations and
   starts systemd. Do not reimplement what that script does: it changes between releases.

```
update.yml   daily: Ubiquiti API -> PR editing uos-version.env
build.yml    on every PR: lint, uosserver.yml + assets.yml (if new), build amd64+arm64,
             vendor-change report, upgrade + data-survival boot test
   merge
publish.yml  on every push to main:  uosserver.yml + assets.yml (if new)  ->  build + push uos-docker
```

### PR checks

`build.yml` (Checks) runs on every pull request:

- **lint**: shellcheck and a sanity check of `uos-version.env` and `migration-assets.env`.
- **base**: extracts the `uosserver` base image when the PR bumps the version, so a version
  bump is built and tested *before* it is merged. The image is Ubiquiti's, checksum-verified, so
  publishing it from a PR is the same as from `main`. Skipped for PRs from forks.
- **assets**: publishes `uosserver-assets` for `migration-assets.env` if missing (same rules).
- **build**: builds the image for amd64 and arm64.
- **smoke (amd64 / arm64)**: on a native runner per architecture, `.github/scripts/smoke-test.sh`
  boots the published `latest`, writes marker data into the Network app's MongoDB and into
  Postgres, then boots the PR's image on that state (an upgrade), stops it and boots it again.
  Each boot must reach systemd `running` with the UniFi OS API and the Network application
  answering, and the markers and the inform address must still be there; on failure it prints
  the failed units and the journal. Run it locally with
  `.github/scripts/smoke-test.sh <image> [<seed-image>]`.
  The amd64 run also writes **what changed in Ubiquiti's image** to the job summary
  (`.github/scripts/vendor-diff.sh`): their entrypoint, service account ids, the Network data
  directory and settings, systemd units and bundled app versions. Read it before merging a
  version bump; each of these has broken an upgrade before.

## Tags

Every merge to `main` publishes `ghcr.io/jacobalberty/uos-docker`:

| Build | Tag |
|---|---|
| first build of a UniFi OS version | `5.1.42` |
| next merge, same UniFi OS version | `5.1.42-1` |
| the one after | `5.1.42-2` |
| first build of the next UniFi OS version | `5.1.43` |

Each build also moves these tags:

| Tag | Points at |
|---|---|
| `6.0` | the newest 6.0.x build |
| `6` | the newest 6.x build |
| `latest` | the newest build |

Use `6` or `6.0` to pick up updates when you pull, or a full tag to control each upgrade.

## Running

See [`compose.example.yaml`](compose.example.yaml). Requirements: cgroup v2 host, `cgroup: host`,
`NET_RAW`/`NET_ADMIN`, and the tmpfs mounts shown. Adopt devices with
`set-inform http://<UOS_SYSTEM_IP>:8080/inform`. All state lives under the seven mounted
directories; back them up (and take `.unf` backups from the UI).

| Variable | Meaning |
|---|---|
| `UOS_SYSTEM_IP` | Hostname or IP devices use for inform |
| `UOS_UUID` | Fixed system UUID (otherwise generated once and kept in `/data/uos_uuid`) |
| `UOS_ALLOW_DOWNGRADE` | `true` to start an older major version on state a newer one has used (refused otherwise) |
| `CERTDIR` | Directory with your TLS certificate, default `/unifi/cert` |
| `CERTNAME` | Certificate file name, default `cert.pem` |
| `CERT_PRIVATE_NAME` | Private key file name, default `privkey.pem` |
| `CERT_IS_CHAIN` | `true` if `CERTNAME` already contains the full chain, default `false` |

## Upgrading from UniFi OS 5 to 6

Change the tag; the upgrade runs by itself on the first start, as Ubiquiti's installer would do
it. Keep the same seven mounts (6.x still uses them, and `/var/lib/unifi` is needed for the move).

1. **First run the last 5.x build** (`5.1.42-7` or later) for a while. On 5.x it runs
   `uof-updater -t top` in the background, which downloads UniFi OS 6 builds of the apps you
   installed or updated from the UI (e.g. a Network version newer than the one bundled with 6.x)
   into `/persistent/dpkg/trixie`. Check it finished with
   `docker exec <container> journalctl -u uos-migrate60-prestage` ("packages pre-staged").
   Skipping this still upgrades, but those apps come up at the versions bundled with 6.x.
2. **Then switch to 6.x.** On the first start the entrypoint copies the Network application's
   data from `/var/lib/unifi` to `/data/unifi/data` (where 6.x keeps it; the originals stay in
   `/var/lib/unifi/.pre-uos6`, delete them once you are happy), and Ubiquiti's entrypoint
   re-owns the databases for 6.x's service accounts, runs `uof-updater -t bottom` and marks the
   migration done in `/persistent/.migrated60`.

Back up the state directories first. Going back to 5.x afterwards is not supported: the image
refuses to start an older major version on newer state (see `UOS_ALLOW_DOWNGRADE`).

## Custom SSL certificate

By default UniFi OS serves a self-signed certificate. To use your own, mount a directory at
`/unifi/cert` (read-only is fine) containing:

```
cert.pem      # the certificate
privkey.pem   # its private key (unencrypted)
chain.pem     # optional: intermediate certificates
ca.pem        # optional: root certificate
```

```yaml
    volumes:
      - ./certs:/unifi/cert:ro
```

On every container start the entrypoint combines `cert.pem` + `chain.pem` + `ca.pem` (or just
`cert.pem` when `CERT_IS_CHAIN=true`), checks that the key matches the certificate, and installs
the result as `/data/unifi-core/config/unifi-core.crt` / `.key`, which is what the console serves
on port 443. Renew by replacing the files and restarting the container. If the files are missing,
mismatched or invalid, a warning is logged and the existing certificate is kept.

Notes:
- A certificate uploaded through the UniFi OS web UI takes precedence over the one installed here.
- This covers the UniFi OS console (443). The Network application's own ports (8443, inform on
  8080) are not changed.

## Repository setup (once)

- Add a `PAT` secret (contents + pull requests: write) so the update PRs trigger the checks. Without
  it, enable Settings > Actions > "Allow GitHub Actions to create and approve pull requests".
- Make `lint`, `build`, `smoke (amd64)` and `smoke (arm64)` required status checks on `main`.
- Run `Extract uosserver base image` manually once to validate the extraction before relying on it.

## Credits

The idea of packaging UniFi OS Server for Docker comes from
[lemker/unifi-os-server](https://github.com/lemker/unifi-os-server).
