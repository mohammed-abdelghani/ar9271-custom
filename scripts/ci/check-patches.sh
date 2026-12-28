#!/usr/bin/env bash
# check-patches.sh — verify that patches/ still describes exactly the delta
# between pristine upstream and the already-patched trees in sources/.
#
# For each patch:
#   1. fetch the pinned upstream source,
#   2. `git apply --check` the patch (must apply cleanly),
#   3. apply it and `diff -r` the result against sources/ (must be identical,
#      modulo upstream-tracked build artifacts and generated files).
#
# Pinned upstream revisions:
#   firmware: qca/open-ath9k-htc-firmware @ e888634a85e7e4e3197b42ab3daa33de5c1744fd
#             (master HEAD on the 2026-11-13 clone date recorded in
#             sources/README.md; later upstream commits are unrelated churn)
#   driver:   kernel.org linux-6.12.116 tarball, subtree
#             drivers/net/wireless/ath/
#
# Env overrides (mainly for CI caching):
#   FW_UPSTREAM_URL / FW_UPSTREAM_COMMIT / KERNEL_TARBALL / WORK_DIR
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FW_PATCH="$ROOT/patches/open-ath9k-htc-firmware-custom.patch"
DRV_PATCH="$ROOT/patches/ath9k-driver-v6.12.116-custom.patch"
FW_SRC="$ROOT/sources/open-ath9k-htc-firmware"
DRV_SRC="$ROOT/sources/linux-6.12.116-ath9k/drivers/net/wireless/ath"

FW_UPSTREAM_URL="${FW_UPSTREAM_URL:-https://github.com/qca/open-ath9k-htc-firmware.git}"
FW_UPSTREAM_COMMIT="${FW_UPSTREAM_COMMIT:-e888634a85e7e4e3197b42ab3daa33de5c1744fd}"
KERNEL_TARBALL="${KERNEL_TARBALL:-https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.116.tar.xz}"
WORK="${WORK_DIR:-$(mktemp -d /tmp/patchcheck.XXXXXX)}"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ---------------------------------------------------------------- firmware --
echo "== firmware: clone pinned upstream =="
git clone --quiet "$FW_UPSTREAM_URL" "$WORK/fw-upstream"
git -C "$WORK/fw-upstream" checkout --quiet "$FW_UPSTREAM_COMMIT"

echo "== firmware: git apply --check =="
git -C "$WORK/fw-upstream" apply --check "$FW_PATCH" \
	|| fail "firmware patch does not apply cleanly to $FW_UPSTREAM_COMMIT"
git -C "$WORK/fw-upstream" apply "$FW_PATCH"

echo "== firmware: diff patched-upstream vs sources/ =="
# upstream tracks a few sboot build artifacts (.o/.out/.map/.objdump) that
# sources/ deliberately excludes, plus generated dirs we never ship.
diff -r \
	-x .git -x toolchain -x build -x dl \
	-x '*.fw' -x '*.o' -x '*.out' -x '*.map' -x '*.objdump' \
	"$WORK/fw-upstream" "$FW_SRC" \
	|| fail "sources/open-ath9k-htc-firmware differs from upstream+patch"
echo "firmware: OK"

# ------------------------------------------------------------------ driver --
echo "== driver: fetch kernel subtree =="
TARBALL="$WORK/linux-6.12.116.tar.xz"
if [ ! -f "$TARBALL" ]; then
	curl -fL --retry 3 -o "$TARBALL" "$KERNEL_TARBALL" \
		|| fail "cannot download $KERNEL_TARBALL"
fi
mkdir -p "$WORK/ktree"
tar -xf "$TARBALL" -C "$WORK/ktree" \
	linux-6.12.116/drivers/net/wireless/ath \
	|| fail "tarball lacks linux-6.12.116/drivers/net/wireless/ath"

# patch paths are a/drivers/net/wireless/ath/... — rebuild that layout
mkdir -p "$WORK/drvroot/drivers/net/wireless"
mv "$WORK/ktree/linux-6.12.116/drivers/net/wireless/ath" \
	"$WORK/drvroot/drivers/net/wireless/ath"

echo "== driver: git apply --check =="
git -C "$WORK/drvroot" init --quiet
git -C "$WORK/drvroot" apply --check "$DRV_PATCH" \
	|| fail "driver patch does not apply cleanly to kernel v6.12.116"
git -C "$WORK/drvroot" apply "$DRV_PATCH"

echo "== driver: diff patched-upstream vs sources/ =="
# sources/ ships only the ath/ top-level files plus the ath9k/ subtree -
# the sibling drivers (ath5k, ath10k, ...) are intentionally not included.
UP_ATH="$WORK/drvroot/drivers/net/wireless/ath"
diff -r "$UP_ATH/ath9k" "$DRV_SRC/ath9k" \
	|| fail "sources ath9k/ differs from upstream+patch"
for f in "$DRV_SRC"/*; do
	[ -d "$f" ] && continue
	cmp -s "$f" "$UP_ATH/$(basename "$f")" \
		|| fail "ath/ top-level file differs or missing upstream: $(basename "$f")"
done
echo "driver: OK"

echo "== patches match sources/: ALL OK =="
