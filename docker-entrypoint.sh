#!/bin/bash
# Adapt the container to Docker, then hand over to Ubiquiti's own entrypoint
# (/root/uos-entrypoint.sh in the base image). That script sets up the platform files, runs the
# per-release upgrade migrations (e.g. 5.x -> 6.x) and execs systemd, so it must not be
# replaced: everything here is only what Ubiquiti's host installer would otherwise do.
#
# Runtime inputs:
#   UOS_SYSTEM_IP  hostname or IP that devices use for inform (http://<it>:8080/inform)
#   UOS_UUID       fixed system UUID; generated once and kept in /data/uos_uuid when unset
#   CERTDIR, CERTNAME, CERT_PRIVATE_NAME, CERT_IS_CHAIN   custom TLS certificate (import-cert.sh)
#   UOS_ALLOW_DOWNGRADE=true   start even though the state was last used by a newer major version
set -eu

major() { local v=${1#v}; echo "${v%%.*}"; }

# --- refuse to run an older major version on newer state ---------------------------------
# /persistent/.config/version is UniFi OS's record of the version that last booted this state.
# Its third field is the major version ("5", or "v6" from 6.x on).
state_major=$(cut -d. -f3 /persistent/.config/version 2>/dev/null || true)
state_major=${state_major#v}
if [ -n "$state_major" ] && [ "$state_major" -gt "$(major "$APP_VERSION")" ] \
   && [ "${UOS_ALLOW_DOWNGRADE:-}" != true ]; then
    echo "This state was last run by UniFi OS $state_major.x; refusing to start $APP_VERSION on it." >&2
    echo "Downgrading across major versions is not supported. Use a $state_major.x image, or set UOS_ALLOW_DOWNGRADE=true." >&2
    exit 1
fi

# --- values Ubiquiti's installer passes to the container ---------------------------------
if [ ! -f /data/uos_uuid ] && [ -z "${UOS_UUID:-}" ]; then
    # random UUID with the version nibble forced to 5; written to /data/uos_uuid by uos-entrypoint.sh
    UOS_UUID=$(sed 's/./5/15' /proc/sys/kernel/random/uuid)
fi
[ -n "${UOS_UUID:-}" ] || UOS_UUID=$(cat /data/uos_uuid)
case "$(dpkg --print-architecture)" in
    amd64) FIRMWARE_PLATFORM=linux-x64 ;;
    arm64) FIRMWARE_PLATFORM=linux-arm64 ;;
    *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;;
esac
export UOS_UUID FIRMWARE_PLATFORM
echo "UOS_UUID=$UOS_UUID platform=$FIRMWARE_PLATFORM version=$APP_VERSION"

# --- directories the services expect ------------------------------------------------------
# Ubiquiti uses named volumes, which start as a copy of the image's directories; bind mounts
# start empty, so create what the services do not create themselves.
install -d -m 0755 -o nginx    -g nginx    /var/log/nginx
install -d -m 0755 -o mongodb  -g mongodb  /var/log/mongodb
install -d -m 0755 -o rabbitmq -g rabbitmq /var/log/rabbitmq
chown -R mongodb:mongodb /var/lib/mongodb

# --- UniFi OS 6 moved the Network application's data -------------------------------------
# 5.x keeps it in /var/lib/unifi, 6.x in /data/unifi/data (/usr/lib/unifi/data points at the
# one in use). Ubiquiti's installer moves it when upgrading; do the same, once. The database is
# copied under a temporary name and renamed when complete, so an interrupted copy is redone on
# the next start. The originals are kept in /var/lib/unifi/.pre-uos6 (delete when happy).
net_data=$(readlink /usr/lib/unifi/data || true)
if [ -n "$net_data" ] && [ "$net_data" != /var/lib/unifi ] \
   && [ -d /var/lib/unifi/db ] && [ ! -d "$net_data/db" ]; then
    echo "moving Network application data from /var/lib/unifi to $net_data"
    [ -d "$net_data" ] || install -d -o unifi -g unifi "$net_data"
    rm -rf "$net_data/db.migrating"
    find /var/lib/unifi -mindepth 1 -maxdepth 1 ! -name db ! -name .pre-uos6 -exec cp -a {} "$net_data/" \;
    cp -a /var/lib/unifi/db "$net_data/db.migrating"
    mv "$net_data/db.migrating" "$net_data/db"
    install -d -m 0700 /var/lib/unifi/.pre-uos6
    find /var/lib/unifi -mindepth 1 -maxdepth 1 ! -name .pre-uos6 -exec mv {} /var/lib/unifi/.pre-uos6/ \;
fi

# --- UniFi OS 5 -> 6 migration files ------------------------------------------------------
# Ubiquiti's installer puts these in /persistent/migrate60 before starting 6.x; uos-entrypoint.sh
# runs `uof-updater -t bottom` from there and removes the directory once the migration is done.
# (On 5.x, uos-migrate60-prestage.service uses the same files for `-t top`.)
assets=/usr/lib/uos-docker/migrate60
if [ "$(major "$APP_VERSION")" -ge 6 ] && [ -n "$state_major" ] && [ "$state_major" -lt 6 ] \
   && [ ! -f /persistent/.migrated60 ] && [ -x "$assets/uof-updater" ]; then
    install -d -m 0755 /persistent/migrate60
    for f in dpkg-status debian-archive-keyring.gpg uof-updater; do
        [ -e "/persistent/migrate60/$f" ] || cp -a "$assets/$f" "/persistent/migrate60/$f"
    done
fi

# --- inform address ----------------------------------------------------------------------
if [ -n "${UOS_SYSTEM_IP:-}" ]; then
    echo "UOS_SYSTEM_IP=$UOS_SYSTEM_IP"
    props=/usr/lib/unifi/data/system.properties
    dir=$(readlink -m /usr/lib/unifi/data)
    [ -d "$dir" ] || install -d -o unifi -g unifi "$dir"
    if grep -qs '^system_ip=' "$props"; then
        sed -i "s|^system_ip=.*|system_ip=$UOS_SYSTEM_IP|" "$props"
    else
        echo "system_ip=$UOS_SYSTEM_IP" >> "$props"
        chown unifi:unifi "$props"
    fi
fi

# --- custom TLS certificate (optional; see README) ---------------------------------------
/usr/local/sbin/uos-import-cert

exec /root/uos-entrypoint.sh
