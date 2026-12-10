#!/bin/bash
# Prepare the container for UniFi OS Server, then hand over to systemd.
#
# Runtime inputs:
#   UOS_SYSTEM_IP  hostname or IP that devices use for inform (http://<it>:8080/inform)
#   UOS_UUID       fixed system UUID; generated once and kept in /data/uos_uuid when unset
#   CERTDIR, CERTNAME, CERT_PRIVATE_NAME, CERT_IS_CHAIN   custom TLS certificate (import-cert.sh)
set -eu

# --- service accounts whose uid/gid changed between releases -----------------------------
# A new image brings a new /etc/passwd, but the state on the volumes keeps the old numeric
# owners (5.x -> 6.x moved postgres from uid 10100 to 100, and the cluster then refuses to start).
# Each boot records the ids in /data/.uos-docker-ids; the next boot re-owns files whose
# account's id has changed since. State from before that record existed is assumed to be 5.x.
volumes=(/persistent /data /srv /var/lib/unifi /var/lib/mongodb /etc/rabbitmq/ssl /var/log)
ids_file=/data/.uos-docker-ids

remap_ids() {  # <file with lines "u <user> <uid>" / "g <group> <gid>">
    local kind name old new e u g p pred=() entries=()
    local -A umap=() gmap=()
    while read -r kind name old; do
        case $kind in
            u) new=$(id -u "$name" 2>/dev/null) || continue
               [ "$new" = "$old" ] || umap[$old]=$new ;;
            g) new=$(getent group "$name" | cut -d: -f3)
               [ -z "$new" ] || [ "$new" = "$old" ] || gmap[$old]=$new ;;
        esac
    done < "$1"
    for old in "${!umap[@]}"; do pred+=(-o -uid "$old"); done
    for old in "${!gmap[@]}"; do pred+=(-o -gid "$old"); done
    [ ${#pred[@]} -gt 0 ] || return 0
    # list everything first, then chown, so swapped ids cannot be remapped twice
    mapfile -d '' entries < <(find "${volumes[@]}" -xdev \( "${pred[@]:1}" \) -printf '%U:%G:%p\0' 2>/dev/null || true)
    for e in "${entries[@]}"; do
        u=${e%%:*}; e=${e#*:}; g=${e%%:*}; p=${e#*:}
        chown -h "${umap[$u]:-$u}:${gmap[$g]:-$g}" "$p"
    done
    echo "re-owned ${#entries[@]} files: uids ${!umap[*]} -> ${umap[*]}, gids ${!gmap[*]} -> ${gmap[*]}"
}

if [ -f "$ids_file" ]; then
    remap_ids "$ids_file"
elif [ -f /data/uos_uuid ]; then
    # existing state from an image without the record: the ids that differ in UniFi OS 5.x
    remap_ids <(printf '%s\n' 'u postgres 10100' 'u ds 101' 'g ds 974')
fi
{ getent passwd | awk -F: '{print "u", $1, $3}'; getent group | awk -F: '{print "g", $1, $3}'; } > "$ids_file"

# --- stable system UUID, persisted in /data ----------------------------------------------
if [ ! -f /data/uos_uuid ]; then
    if [ -n "${UOS_UUID:-}" ]; then
        echo "$UOS_UUID" > /data/uos_uuid
    else
        # random UUID with the version nibble forced to 5
        sed 's/./5/15' /proc/sys/kernel/random/uuid > /data/uos_uuid
    fi
fi
echo "UOS_UUID=$(cat /data/uos_uuid)"

# --- platform identity files UniFi OS reads ----------------------------------------------
case "$(dpkg --print-architecture)" in
    amd64) platform=linux-x64 ;;
    arm64) platform=arm64 ;;
    *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;;
esac
echo "$platform"       > /usr/lib/platform
echo "$PRODUCT_NAME"   > /usr/lib/product_name
echo "$APP_MODEL"      > /usr/lib/app_model
echo "$APP_MODEL.0000000.$APP_VERSION.0000000.000000.0000" > /usr/lib/version
echo "platform=$platform product=$PRODUCT_NAME model=$APP_MODEL version=$APP_VERSION"

# --- network: UniFi OS expects eth0; on a macvlan/bridge setup it may only see tap0 -------
if [ ! -d /sys/devices/virtual/net/eth0 ] && [ -d /sys/devices/virtual/net/tap0 ]; then
    ip link add name eth0 link tap0 type macvlan
    ip link set eth0 up
fi

# --- directories the services expect on the (bind-mounted) volumes -----------------------
install -d -m 0755 -o nginx    -g nginx    /var/log/nginx
install -d -m 0755 -o mongodb  -g mongodb  /var/log/mongodb
install -d -m 0755 -o rabbitmq -g rabbitmq /var/log/rabbitmq
chown -R mongodb:mongodb /var/lib/mongodb

# Network 10.6.77+ looks for a unit named unifi-mongodb. UniFi OS 6 ships its own (and masks
# mongodb.service); only alias mongodb.service on releases that do not, or the Network app
# would require a masked unit and never start.
alias_unit=/etc/systemd/system/unifi-mongodb.service
if [ -e /lib/systemd/system/unifi-mongodb.service ]; then
    if [ -L "$alias_unit" ] && [ "$(readlink "$alias_unit")" = /lib/systemd/system/mongodb.service ]; then
        rm "$alias_unit"
    fi
elif [ ! -e "$alias_unit" ]; then
    ln -s /lib/systemd/system/mongodb.service "$alias_unit"
fi

# --- inform address ----------------------------------------------------------------------
if [ -n "${UOS_SYSTEM_IP:-}" ]; then
    props=/var/lib/unifi/system.properties
    echo "UOS_SYSTEM_IP=$UOS_SYSTEM_IP"
    if grep -qs '^system_ip=' "$props"; then
        sed -i "s|^system_ip=.*|system_ip=$UOS_SYSTEM_IP|" "$props"
    else
        echo "system_ip=$UOS_SYSTEM_IP" >> "$props"
    fi
fi

# --- custom TLS certificate (optional; see README) ---------------------------------------
/usr/local/sbin/uos-import-cert

exec /sbin/init
