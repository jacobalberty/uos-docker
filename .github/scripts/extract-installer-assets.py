#!/usr/bin/env python3
"""Copy the migration files out of a UniFi OS Server installer.

The installer is an executable with a zip archive appended; besides the image it holds the
files its host-side upgrade copies into the container. Writes, under <out-dir>:
  migrate60/uof-updater, migrate60/dpkg-status, migrate60/debian-archive-keyring.gpg
  installer/mounts.json, installer/portmap.json   (the installer's volume and port layout)
usage: extract-installer-assets.py <installer> <out-dir>
"""
import os
import sys
import zipfile

FILES = {
    "trixie.uof.updater": ("migrate60/uof-updater", 0o755),
    "trixie.dpkg.status": ("migrate60/dpkg-status", 0o644),
    "trixie.debian.keyring": ("migrate60/debian-archive-keyring.gpg", 0o644),
    "mounts.json": ("installer/mounts.json", 0o644),
    "portmap.json": ("installer/portmap.json", 0o644),
}


def main() -> int:
    installer, out = sys.argv[1], sys.argv[2]
    with zipfile.ZipFile(installer) as z:
        names = set(z.namelist())
        missing = sorted(set(FILES) - names)
        if missing:
            print(f"{installer}: missing {missing} (has {sorted(names)})", file=sys.stderr)
            return 1
        for name, (dest, mode) in FILES.items():
            path = os.path.join(out, dest)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with z.open(name) as src, open(path, "wb") as dst:
                while chunk := src.read(1 << 20):
                    dst.write(chunk)
            os.chmod(path, mode)
            print(f"{dest} ({os.path.getsize(path)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
