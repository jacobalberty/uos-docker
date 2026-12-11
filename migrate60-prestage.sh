#!/bin/bash
# UniFi OS 5.x: pre-stage the Debian 13 builds of the apps installed through the app manager, so
# that after the upgrade to 6.x ubnt-dpkg-restore reinstalls them instead of falling back to the
# versions bundled with the image. This is `uof-updater -t top`, which Ubiquiti's installer runs
# in the old container before switching to 6.x; the 6.x image runs `-t bottom` (see
# docker-entrypoint.sh). Best effort: if it fails, the upgrade still works, with bundled versions.
set -u
assets=/usr/lib/uos-docker/migrate60
dest=/persistent/migrate60

# shellcheck source=/dev/null
. /etc/os-release
if [ "${VERSION_CODENAME:-}" != bullseye ]; then
    exit 0
fi

# the installer waits for unifi-core before running it
for _ in $(seq 1 60); do
    curl -fs -o /dev/null http://127.0.0.1/api/ping && break
    sleep 10
done

install -d -m 0755 "$dest"
for f in dpkg-status debian-archive-keyring.gpg uof-updater; do
    cp -a "$assets/$f" "$dest/$f"
done
echo "running uof-updater -t top"
if timeout 10m "$dest/uof-updater" -t top; then
    echo "UniFi OS 6 packages pre-staged"
else
    echo "uof-updater -t top failed (exit $?); the 6.x upgrade will use the bundled app versions" >&2
fi
exit 0
