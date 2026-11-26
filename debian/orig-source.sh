#!/bin/bash
# Fetch the upstream binaries, verify them, and assemble the orig tarball.
#
# This exists because uscan cannot do it. uscan expects an upstream ARCHIVE it
# can repack; viu publishes bare ELF binaries as release assets, one per target
# triple, with no tarball, no checksum file and no signature. So debian/watch
# is useful only for noticing that a new version exists - "uscan --report" -
# and the fetching happens here.
#
# ON THE CHECKSUMS, because the guarantee is weaker than it looks: upstream
# publishes none, so on a FIRST fetch of a new version this script writes down
# what it got, and on every later run it checks against what was written down.
# That catches a retagged release, a truncated download and a corrupted mirror.
# It cannot catch a release that was wrong when it was first fetched. Compare
# against the zellij package in this estate, where upstream does publish a sum.
set -euo pipefail

version="${1:?usage: $0 <upstream-version>}"
here="$(cd "$(dirname "$0")" && pwd)"
sums="$here/upstream/checksums"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

base="https://github.com/atanunq/viu/releases/download/v${version}"
for triple in x86_64 aarch64; do
    echo "fetching viu-${triple}" >&2
    curl -fsSL -o "$work/viu-${triple}" \
        "${base}/viu-${triple}-unknown-linux-musl"
done

cd "$work"
if [ -s "$sums" ] && grep -q " viu-x86_64$" "$sums"; then
    echo "verifying against $sums" >&2
    sha256sum --check --strict "$sums"
else
    echo "NO RECORDED SUMS - writing what was fetched; verify by hand" >&2
    sha256sum viu-x86_64 viu-aarch64 > "$sums"
    cat "$sums" >&2
fi

tar --sort=name --owner=root:0 --group=root:0 --mtime="@0" \
    -czf "$here/../../viu_${version}.orig.tar.gz" viu-x86_64 viu-aarch64
echo "wrote ../viu_${version}.orig.tar.gz" >&2
