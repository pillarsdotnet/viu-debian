#!/bin/bash
# Fetch everything the source build needs and write it as an orig tarball plus
# two components, so dpkg-buildpackage builds offline:
#
#   viu_<v>.orig.tar.gz         upstream's source, at the pinned commit
#   viu_<v>.orig-vendor.tar.gz  every crate, from "cargo vendor --locked"
#
# BUILT FROM SOURCE, NOT REPACKAGED, and the reason is the scan rather than
# anything wrong with upstream's binary. A prebuilt Rust binary carries no
# record of what went into it: unlike Go, Rust embeds no module list, so
# `trivy rootfs` over upstream's binary reports "0 language-specific files"
# and the zero-findings rule passes without having read anything. Measured
# 2026-12-09 on this package: a plain build scans as nothing, the same build
# through "cargo auditable" scans as "rustbinary" with its crate list. The
# gate is only worth running on a binary we built with the audit data in it.
#
# THE SOURCE IS PINNED TO A COMMIT, NOT TO A SUM OF A DOWNLOAD, and that is
# the stronger of the two. Upstream publishes no checksum for its source, so a
# sum recorded here would be one we invented from our own first download - it
# catches a retagged release and a corrupted mirror, but it attests to nothing
# upstream ever said. A commit id is upstream's own name for the tree, which
# the tag resolves to and which every clone verifies on arrival. A moved tag
# fails the check below instead of being packaged.
#
# THE TOOLCHAIN IS A PACKAGE, from Ubuntu's own Rust backport staging PPA - the
# one their rustc maintainer documentation names - which roles/sources
# references on the fleet as well. Every build requisite is then an apt package
# from a repository the estate already trusts, and that is the point: a
# toolchain curl'd from static.rust-lang.org and checked against a sum
# committed here was a second, private supply chain for the one component that
# compiles everything else. The archive alone cannot serve - it carries 1.97 at
# best in both series, while rumdl, ruff and uv declare rust-version 1.98,
# which cargo enforces. Which compiler is used is declared in exactly one
# place, debian/control's Build-Depends, and read from there below and by
# debian/rules.
#
# CRATES ARE VERIFIED BY CARGO, not by a sum recorded here: Cargo.lock carries
# a SHA-256 for every crate, "cargo vendor --locked" refuses to resolve
# anything the lock does not cover, and each vendored crate keeps its
# .cargo-checksum.json, which cargo re-checks on every build. The toolchain
# needs no sums here at all: apt verified the PPA's signature against a key
# fetched by fingerprint before it installed a byte.
set -euo pipefail

UPSTREAM_GIT=https://github.com/atanunq/viu.git

version="${1:?usage: $0 <upstream-version>}"
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../.."
work="$(mktemp -d)"
trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# The commit the release tag names, bumped with the version. Read from a file
# rather than hardcoded here so that following a new release touches the
# version, the changelog and this one line, and nothing else.
commit="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' \
    "$here/upstream/source-commit" | tr -d '[:space:]')"
if ! printf '%s' "$commit" | grep -qE '^[0-9a-f]{40}$'; then
    echo "FATAL: debian/upstream/source-commit is not a full commit id." >&2
    exit 1
fi

# WHICH RUST, read from debian/control rather than written out here, so the
# compiler is declared in one place only: apt installs what Build-Depends
# names, this uses what apt installed, and debian/rules reads the same line the
# same way. Ubuntu's versioned rust packages install outside PATH, under
# /usr/lib/rust-<x.y>/bin, so the directory has to be named rather than found.
rustc_pkg="$(grep -oE '\brustc-1\.[0-9]+' "$here/control" | head -1 || true)"
if [ -z "$rustc_pkg" ]; then
    echo "FATAL: debian/control's Build-Depends names no rustc-<x.y>, so this" >&2
    echo "script cannot tell which compiler apt was asked for." >&2
    exit 1
fi
RUST_BIN="/usr/lib/rust-${rustc_pkg#rustc-}/bin"
if [ ! -x "$RUST_BIN/cargo" ]; then
    echo "FATAL: ${rustc_pkg} is not installed - no ${RUST_BIN}/cargo." >&2
    echo "Install this package's build dependencies first." >&2
    exit 1
fi
"$RUST_BIN/rustc" --version >&2

export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH="$(dpkg-parsechangelog -l "$here/changelog" -STimestamp)"

# Reproducible archives, dated from debian/changelog rather than 1970.
# Not --mtime="@0": dpkg-deb clamps mtimes DOWN to SOURCE_DATE_EPOCH and will
# not raise one, so a 1970 tree ships files dated 1970.
pack() { # <directory under $work> <output>
    tar -C "$work" --sort=name --owner=0 --group=0 --numeric-owner \
        --mtime="@$SOURCE_DATE_EPOCH" -cf - "$1" | gzip -n > "$2"
    echo "wrote $(basename "$2")" >&2
}

echo "cloning viu v${version} at ${commit}" >&2
# No --no-tags: with --branch naming an annotated tag, git then leaves
# refs/tags/<tag> pointing at a tag object it never fetched and warns "is not
# a commit!" on every later read of the repository. Harmless but alarming in a
# build log, and the shallow clone fetches only this tag's objects anyway.
git -c advice.detachedHead=false clone --quiet --depth 1 \
    --branch "v${version}" "$UPSTREAM_GIT" "$work/clone"
got="$(git -C "$work/clone" rev-parse HEAD)"
if [ "$got" != "$commit" ]; then
    echo "REFUSING: tag v${version} is not the commit this packaging pins." >&2
    echo "  pinned: $commit" >&2
    echo "  found:  $got" >&2
    echo "Upstream moved the tag, or the version is wrong. Read the" >&2
    echo "difference before raising debian/upstream/source-commit." >&2
    exit 1
fi
# A submodule would make the tree above incomplete without saying so, and the
# build would fail much later with a missing path. Refuse while it is cheap to
# understand.
if [ -e "$work/clone/.gitmodules" ]; then
    echo "REFUSING: upstream now uses submodules, which this script does" >&2
    echo "not fetch. The orig would be missing their contents." >&2
    exit 1
fi
test -f "$work/clone/Cargo.lock" || {
    echo "REFUSING: no Cargo.lock at ${commit}, so the crate set is not" >&2
    echo "pinned and --locked below could not hold anything to account." >&2
    exit 1
}
rm -rf "$work/clone/.git"
mv "$work/clone" "$work/viu-${version}"

echo "vendoring crates" >&2
# --locked, so this cannot quietly resolve to a crate Cargo.lock does not
# name. CARGO_HOME inside $work keeps the registry cache out of $HOME.
( cd "$work/viu-${version}" \
  && CARGO_HOME="$work/cargohome" PATH="$RUST_BIN:$PATH" \
     cargo vendor --locked "$work/vendor" >/dev/null )
echo "vendored $(find "$work/vendor" -maxdepth 1 -mindepth 1 -type d | wc -l) crates" >&2

pack "viu-${version}" "$out/viu_${version}.orig.tar.gz"
pack vendor "$out/viu_${version}.orig-vendor.tar.gz"
