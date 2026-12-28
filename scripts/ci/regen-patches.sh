#!/usr/bin/env bash
# regen-patches.sh — regenerate patches/*.patch so they describe exactly the
# delta between pristine upstream and the patched trees in sources/.
#
# For each tree it builds upstream+old-patch is NOT used; instead it overlays
# sources/ onto a pristine upstream checkout and emits `git diff` of the
# result, which is exactly what scripts/ci/check-patches.sh verifies.
#
# Pinned upstream revisions (must match check-patches.sh):
#   firmware: qca/open-ath9k-htc-firmware @ e888634a85e7e4e3197b42ab3daa33de5c1744fd
#   driver:   kernel.org linux-6.12.116 tarball, subtree
#             drivers/net/wireless/ath/
#
# Usage: scripts/ci/regen-patches.sh [work-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FW_PATCH_OUT="$ROOT/patches/open-ath9k-htc-firmware-custom.patch"
DRV_PATCH_OUT="$ROOT/patches/ath9k-driver-v6.12.116-custom.patch"
FW_SRC="$ROOT/sources/open-ath9k-htc-firmware"
DRV_SRC="$ROOT/sources/linux-6.12.116-ath9k/drivers/net/wireless/ath"

FW_UPSTREAM_URL="${FW_UPSTREAM_URL:-https://github.com/qca/open-ath9k-htc-firmware.git}"
FW_UPSTREAM_COMMIT="${FW_UPSTREAM_COMMIT:-e888634a85e7e4e3197b42ab3daa33de5c1744fd}"
KERNEL_TARBALL="${KERNEL_TARBALL:-https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.116.tar.xz}"
WORK="${1:-$(mktemp -d /tmp/patchregen.XXXXXX)}"

log() { echo "== $* =="; }

# ------------------------------------------------------------- firmware --
log "firmware: clone pinned upstream"
rm -rf "$WORK/fw-upstream"
git clone --quiet "$FW_UPSTREAM_URL" "$WORK/fw-upstream"
git -C "$WORK/fw-upstream" checkout --quiet "$FW_UPSTREAM_COMMIT"

# Overlay sources/ onto the pristine tree. Upstream tracks a few sboot build
# artifacts (*.o/*.out/*.map/*.objdump) that sources/ deliberately excludes;
# --delete would record their removal, so delete everything EXCEPT those,
# then restore any upstream file that sources/ simply does not ship.
rsync -a --delete \
	--exclude='.git' \
	--exclude='*.fw' --exclude='*.o' --exclude='*.out' \
	--exclude='*.map' --exclude='*.objdump' \
	--exclude='toolchain' --exclude='build' --exclude='dl' \
	"$FW_SRC/" "$WORK/fw-upstream/"
# Restore upstream-tracked files that sources/ intentionally omits.
git -C "$WORK/fw-upstream" ls-files -d | while read -r f; do
	git -C "$WORK/fw-upstream" checkout -- "$f"
done

git -C "$WORK/fw-upstream" add -A
git -C "$WORK/fw-upstream" diff --cached --binary > "$FW_PATCH_OUT"
echo "wrote $FW_PATCH_OUT ($(wc -l < "$FW_PATCH_OUT") lines)"

# ----------------------------------------------------------------- driver --
log "driver: fetch kernel subtree"
TARBALL="$WORK/linux-6.12.116.tar.xz"
if [ ! -f "$TARBALL" ]; then
	curl -fL --retry 3 -o "$TARBALL" "$KERNEL_TARBALL"
fi
rm -rf "$WORK/drvroot"
mkdir -p "$WORK/drvroot/drivers/net/wireless"
tar -xf "$TARBALL" -C "$WORK" \
	linux-6.12.116/drivers/net/wireless/ath
mv "$WORK/linux-6.12.116/drivers/net/wireless/ath" \
	"$WORK/drvroot/drivers/net/wireless/ath"
rm -rf "$WORK/linux-6.12.116"

# Commit the pristine ath/ subtree first so the final diff is against
# upstream, not the empty tree.
git -C "$WORK/drvroot" init --quiet
git -C "$WORK/drvroot" add -A
git -C "$WORK/drvroot" -c user.email=regen@local -c user.name=regen \
	commit --quiet -m upstream

# sources/ ships only the ath/ top-level files plus the ath9k/ subtree; the
# sibling drivers are intentionally absent, so overlay file-by-file instead
# of rsync --delete (which would delete them from the upstream tree).
UP_ATH="$WORK/drvroot/drivers/net/wireless/ath"
for f in "$DRV_SRC"/*; do
	[ -d "$f" ] && continue
	cp "$f" "$UP_ATH/$(basename "$f")"
done
rsync -a --delete "$DRV_SRC/ath9k/" "$UP_ATH/ath9k/"

git -C "$WORK/drvroot" add -A
git -C "$WORK/drvroot" diff --cached --binary > "$DRV_PATCH_OUT"
echo "wrote $DRV_PATCH_OUT ($(wc -l < "$DRV_PATCH_OUT") lines)"

log "done - verify with scripts/ci/check-patches.sh"
