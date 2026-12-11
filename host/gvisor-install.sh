#!/usr/bin/env bash
# kib's gVisor: Google's sha512-checked release, with runsc and its sentry rebuilt from the
# matching commit plus host/gvisor/*.patch in a pinned golang container (microvm.md, "kib's gVisor
# patches"). Linux only: run where the engine's Docker is (this user, VM root, or root for
# rootful). A finished dir is kept, so a half-built one is never registered.
# Usage: gvisor-install.sh <dir> <release> <sha512> <commit> <golang image>
set -euo pipefail
dir=$1 release=$2 sha=$3 commit=$4 image=$5
patches="$(cd "$(dirname "${BASH_SOURCE[0]}")/gvisor" && pwd)"
finished="$dir/.kib-built"
[ -e "$finished" ] && exit 0

rm -rf "$dir" && mkdir -p "$dir" && cd "$dir"
echo "1/2 downloading gVisor $release (Google's release, sha512-checked)" >&2
curl -fL --progress-bar -o gvisor.tar.bz2 \
    "https://storage.googleapis.com/gvisor/releases/release/$release/$(uname -m)/gvisor.tar.bz2"
echo "$sha  gvisor.tar.bz2" | sha512sum -c --quiet
# python3, not tar -j: the VM has no bzip2. filter= is 3.12+; older hosts rely on the sha512.
python3 -c 'import tarfile as t
t.open("gvisor.tar.bz2").extractall(**({"filter": "data"} if hasattr(t, "data_filter") else {}))'
rm gvisor.tar.bz2

echo "2/2 rebuilding runsc and its sentry with kib's patches (a few minutes, once per pin)" >&2
# Pure Go like the release: a cgo runsc re-execs itself to drop caps and dies in the sandbox.
# The go branch carries no _test.go files, so the patches' tests stay out.
# shellcheck disable=SC2016 # the container's bash expands them
docker run --rm -e CGO_ENABLED=0 -v "$dir:/out" -v "$patches:/patches:ro" "$image" bash -ec '
    set -o pipefail
    build() { # <name> <output> <package>: a live package count, the log tail if it fails
        go build -v -trimpath -o "$2" "$3" 2>&1 | tee /build.log \
            | awk -v name="$1" "{ printf \"\r  %s: %d packages\", name, NR; fflush() } END { print \"\" }" \
            || { tail -n 20 /build.log && exit 1; }
    }
    git init -q /g && cd /g
    git fetch -q --depth 1 https://github.com/google/gvisor.git "$1"
    git checkout -q FETCH_HEAD
    git apply --exclude="*_test.go" /patches/*.patch
    build runsc /out/runsc ./runsc
    build sentry /out/gvisor-bin/gvisor_sentry ./runsc/cmd/sentry' \
    _ "$commit" >&2
docker rmi "$image" >/dev/null 2>&1 || true # ~1 GB, needed again only at the next pin
touch "$finished"
