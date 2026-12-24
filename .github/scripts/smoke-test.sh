#!/usr/bin/env bash
# Boot an image the way compose.example.yaml runs it and check that UniFi OS actually comes up.
# usage: smoke-test.sh <image> [<seed-image>]
#
#   1. (optional) boot <seed-image> on an empty state directory, so <image> is tested as an
#      upgrade from it. If the seed does not come up, carry on from an empty state instead.
#   2. boot <image> on that state and wait until it is healthy
#   3. stop it (must shut down cleanly) and boot it again on the same state
#
# "Healthy" means: systemd reaches `running` (not `degraded`), unifi-core answers on
# https://127.0.0.1/api/system, and the Network application answers through the console's proxy.
# After the first healthy boot, markers are written to the Network app's MongoDB (in a database of
# their own: on a console that is not set up, the Network app clears its own on start) and Postgres;
# every later boot must still have them and the inform address (UOS_SYSTEM_IP), so an upgrade that
# loses or orphans data fails. PostgreSQL's config is also given an old zone name (US/Central),
# as 5.x installs may have, which later boots must accept. On failure the container's logs, failed units and journal are printed.
set -euo pipefail

image=${1:?usage: smoke-test.sh <image> [<seed-image>]}
seed=${2:-}
boot_timeout=${BOOT_TIMEOUT:-600}
name=uos-smoke-$$
state=$(mktemp -d)

cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  # the state is owned by container users; remove it from inside a container
  docker run --rm -v "$state:/state" --entrypoint /bin/sh "$image" -c 'rm -rf /state/*' >/dev/null 2>&1 || true
  rm -rf "$state" 2>/dev/null || true
}
trap cleanup EXIT

start() {
  local img=$1 dir args=()
  for dir in persistent var/log data srv var/lib/unifi var/lib/mongodb etc/rabbitmq/ssl; do
    mkdir -p "$state/$dir"
    args+=(-v "$state/$dir:/$dir")
  done
  docker run -d --name "$name" \
    --cgroupns host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
    --cap-add NET_RAW --cap-add NET_ADMIN \
    --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp:exec --tmpfs /var/lib/journal \
    --tmpfs /var/opt/unifi/tmp:size=64m \
    -e TZ=UTC -e UOS_SYSTEM_IP=127.0.0.1 \
    "${args[@]}" "$img" >/dev/null
}

in_container() { docker exec "$name" "$@"; }

healthy() {
  [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] || return 2
  [ "$(in_container systemctl is-system-running 2>/dev/null)" = running ] || return 1
  in_container curl -fsk https://127.0.0.1/api/system 2>/dev/null | grep -q '"name"' || return 1
  in_container curl -fsk https://127.0.0.1/proxy/network/status 2>/dev/null | grep -q '"rc":"ok"' || return 1
}

wait_healthy() {
  local deadline=$((SECONDS + boot_timeout)) rc
  while :; do
    rc=0; healthy || rc=$?
    case $rc in
      0) echo "healthy after ${SECONDS}s"; return 0 ;;
      2) echo "container exited" >&2; return 1 ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "not healthy within ${boot_timeout}s (systemd: $(in_container systemctl is-system-running 2>&1 || true))" >&2
      return 1
    fi
    sleep 10
  done
}

marker="uos-docker-smoke-$$"

write_markers() {
  in_container mongo --quiet --port 27117 uosdocker_smoke --eval "db.marker.insert({marker: '$marker'})" >/dev/null
  in_container runuser -u postgres -- psql -qc "CREATE TABLE uosdocker_smoke AS SELECT '$marker'::text AS marker"
  echo "wrote data markers"
}

# Like an install first set up on 5.x with an old zone name in TZ: PostgreSQL's config keeps it,
# and every later boot must still start with it.
use_legacy_timezone() {
  local conf
  conf=$(in_container runuser -u postgres -- psql -tAc 'SHOW config_file')
  in_container sed -i -E "s#^(log_timezone|timezone) *=.*#\1 = 'US/Central'#" "$conf"
  echo "set PostgreSQL to the old zone name US/Central"
}

check_markers() {
  local ok=0
  if in_container mongo --quiet --port 27117 uosdocker_smoke --eval "db.marker.count({marker: '$marker'})" 2>/dev/null | grep -qx 1; then
    echo "Network database marker: present"
  else
    echo "::error::Network database marker is missing: the Network app's data did not survive"; ok=1
  fi
  if [ "$(in_container runuser -u postgres -- psql -tAc 'SELECT marker FROM uosdocker_smoke' 2>/dev/null)" = "$marker" ]; then
    echo "Postgres marker: present"
  else
    echo "::error::Postgres marker is missing: UniFi OS's database did not survive"; ok=1
  fi
  if in_container grep -qx 'system_ip=127.0.0.1' /usr/lib/unifi/data/system.properties; then
    echo "inform address: applied"
  else
    echo "::error::system_ip=127.0.0.1 (UOS_SYSTEM_IP) is not in the Network app's system.properties"; ok=1
  fi
  return $ok
}

diagnose() {
  echo "::group::container logs"; docker logs "$name" 2>&1 | tail -n 100 || true; echo "::endgroup::"
  echo "::group::failed units"; in_container systemctl --failed --no-pager 2>&1 || true; echo "::endgroup::"
  echo "::group::journal (warnings and worse)"
  in_container journalctl -b --no-pager -p warning 2>&1 | tail -n 300 || true
  echo "::endgroup::"
}

# boot <image> <what>: start, wait, and on failure print diagnostics and exit
boot() {
  SECONDS=0
  echo "--- $2: $1"
  start "$1"
  if ! wait_healthy; then
    diagnose
    echo "::error::$2: $1 did not come up"
    exit 1
  fi
}

# informational: the 5.x pre-stage for the 6.x upgrade (uof-updater -t top) is best effort
report_prestage() {
  in_container systemctl cat uos-migrate60-prestage.service >/dev/null 2>&1 || return 0
  echo "uos-migrate60-prestage: $(in_container systemctl show -p ActiveState,SubState,Result --value uos-migrate60-prestage.service | paste -sd/)"
  in_container journalctl -u uos-migrate60-prestage --no-pager -o cat 2>/dev/null | tail -n 5 | sed 's/^/  /'
  in_container test -e /persistent/dpkg/trixie/.cache-complete && echo "  /persistent/dpkg/trixie/.cache-complete present"
  in_container test -e /persistent/.migrated60 && echo "  /persistent/.migrated60 present (5 -> 6 migration done)"
  return 0
}

stop() {
  local code
  report_prestage
  SECONDS=0
  docker stop -t 180 "$name" >/dev/null
  code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
  echo "stopped after ${SECONDS}s, exit code $code"
  if [ "$code" = 137 ]; then
    echo "::error::$name did not shut down within 180s and was killed"
    exit 1
  fi
  docker rm "$name" >/dev/null
}

seeded=
if [ -n "$seed" ]; then
  SECONDS=0
  echo "--- seed state: $seed"
  start "$seed"
  if wait_healthy && write_markers && use_legacy_timezone; then
    stop
    seeded=yes
  else
    echo "::warning::seed image $seed did not come up; testing $image from an empty state instead"
    docker rm -f "$name" >/dev/null
    docker run --rm -v "$state:/state" --entrypoint /bin/sh "$image" -c 'rm -rf /state/*'
  fi
fi

boot "$image" "$([ -n "$seeded" ] && echo "upgrade boot" || echo "first boot")"
if [ -n "$seeded" ]; then
  check_markers || { diagnose; exit 1; }
else
  write_markers
  use_legacy_timezone
fi
stop
boot "$image" "restart on existing state"
check_markers || { diagnose; exit 1; }
stop
echo "smoke test passed: $image"
