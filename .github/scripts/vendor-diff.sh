#!/usr/bin/env bash
# Report, as Markdown, what Ubiquiti changed between two images in the places this repo depends
# on: their entrypoint (which ours hands over to), service account ids, the Network app's data
# location and settings, the systemd units, and the bundled app versions. Each of these has
# broken an upgrade before; a reviewer should read the diff before merging a version bump.
# usage: vendor-diff.sh <old-image> <new-image>
set -euo pipefail
old=${1:?usage: vendor-diff.sh <old-image> <new-image>}
new=${2:?usage: vendor-diff.sh <old-image> <new-image>}

sections=(
  "Ubiquiti's entrypoint (/root/uos-entrypoint.sh)|cat /root/uos-entrypoint.sh"
  "Service accounts (user:uid:gid)|getent passwd | cut -d: -f1,3,4 | sort"
  "Groups (group:gid)|getent group | cut -d: -f1,3 | sort"
  "Network app data directory|readlink /usr/lib/unifi/data"
  "Network app settings (/etc/default/unifi)|grep -vE '^[[:space:]]*(#|\$)' /etc/default/unifi"
  "systemd units|ls /lib/systemd/system /etc/systemd/system | grep -E '\\.(service|timer)\$' | sort -u"
  "Bundled apps|dpkg-query -W -f '\${Package} \${Version}\\n' | grep -E '^(unifi|uos|ulp|uid|ucs|mongodb-server |postgresql-[0-9]+ |rabbitmq-server )' | sort"
)

version() { docker run --rm --entrypoint /bin/sh "$1" -c 'echo "${APP_VERSION:-unknown}"'; }
echo "## Changes in Ubiquiti's image: $(version "$old") → $(version "$new")"
echo
changed=0
for s in "${sections[@]}"; do
  title=${s%%|*}; cmd=${s#*|}
  a=$(docker run --rm --entrypoint /bin/bash "$old" -c "$cmd" 2>&1 || true)
  b=$(docker run --rm --entrypoint /bin/bash "$new" -c "$cmd" 2>&1 || true)
  if [ "$a" = "$b" ]; then
    echo "- $title: unchanged"
  else
    changed=1
    echo
    echo "<details open><summary><b>$title</b></summary>"
    echo
    echo '```diff'
    diff -u <(echo "$a") <(echo "$b") | tail -n +3 || true
    echo '```'
    echo "</details>"
    echo
  fi
done
[ "$changed" = 0 ] || echo $'\n**Review these changes**: docker-entrypoint.sh, the smoke test and compose.example.yaml may need to follow.'
