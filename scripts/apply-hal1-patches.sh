#!/usr/bin/env bash
# Apply LineageOS-UL Camera HAL1 support and the M301 180° preview/video fix
# inside a lineage-20-td source tree.
#
# Usage:
#   ./scripts/apply-hal1-patches.sh [lineage-20-td-root]
#
# Android 13 dropped Camera HAL1 (device@1.0). The Conrain M301 stock vendor
# still registers the 32-bit HAL1 server at device@1.0/internal/0.

set -euo pipefail

TREE="${1:-.}"
[[ -d "$TREE" ]] || { echo "error: tree not found: $TREE" >&2; exit 1; }
TREE="$(cd "$TREE" && pwd)"

BASE_DIR="$TREE/frameworks/base"
AV_DIR="$TREE/frameworks/av"
UL_BASE_URL="https://github.com/LineageOS-UL/android_frameworks_base.git"
UL_AV_URL="https://github.com/LineageOS-UL/android_frameworks_av.git"
UL_BRANCH="lineage-20.0"
BACKUP_BRANCH="pre-hal1"
CAMERA_SOURCE_COMMIT="48752303ff"
RENDERER_REL="core/java/android/hardware/camera2/legacy/SurfaceTextureRenderer.java"

die() {
    echo "error: $*" >&2
    exit 1
}

need_repo() {
    local dir="$1"
    [[ -d "$dir/.git" || -f "$dir/.git" ]] || die "not a git checkout: $dir"
}

ensure_clean_or_ours() {
    local dir="$1"
    if [[ -n "$(git -C "$dir" status --porcelain)" ]]; then
        die "$dir has uncommitted changes; commit or stash them first"
    fi
}

ensure_backup_branch() {
    local dir="$1"
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$BACKUP_BRANCH"; then
        echo "backup branch $BACKUP_BRANCH already exists in $dir"
    else
        git -C "$dir" branch "$BACKUP_BRANCH"
        echo "created backup branch $BACKUP_BRANCH in $dir"
    fi
}

ensure_ul_remote() {
    local dir="$1"
    local url="$2"
    if git -C "$dir" remote get-url lineage-ul >/dev/null 2>&1; then
        git -C "$dir" remote set-url lineage-ul "$url"
    else
        git -C "$dir" remote add lineage-ul "$url"
    fi
    git -C "$dir" fetch lineage-ul "$UL_BRANCH"
}

merge_ul() {
    local dir="$1"
    echo "merging LineageOS-UL/$UL_BRANCH into $dir"
    if git -C "$dir" merge-base --is-ancestor "lineage-ul/$UL_BRANCH" HEAD; then
        echo "LineageOS-UL/$UL_BRANCH is already merged in $dir"
        return
    fi
    git -C "$dir" merge --no-edit "lineage-ul/$UL_BRANCH"
}

revert_if_present() {
    local dir="$1"
    local commit="$2"
    if ! git -C "$dir" cat-file -e "${commit}^{commit}" 2>/dev/null; then
        die "commit $commit not found in $dir after the LineageOS-UL merge"
    fi
    if git -C "$dir" merge-base --is-ancestor "$commit" HEAD; then
        if git -C "$dir" log --grep="This reverts commit ${commit}" --fixed-strings -n 1 --oneline | grep -q .; then
            echo "commit $commit already reverted in $dir"
            return
        fi
        echo "reverting Qualcomm-only commit $commit in $dir"
        git -C "$dir" revert --no-edit "$commit"
    else
        echo "commit $commit is not an ancestor of HEAD in $dir; skipping revert"
    fi
}

ensure_camera_parameters_bp() {
    local bp="$AV_DIR/camera/Android.bp"
    [[ -f "$bp" ]] || die "missing $bp"
    if grep -Fq '"CameraParameters.cpp",' "$bp"; then
        echo "camera/Android.bp already lists \"CameraParameters.cpp\","
        return
    fi
    echo "inserting \"CameraParameters.cpp\", into libcamera_client srcs"
    python3 - "$bp" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text()
needle = '"CameraParameters.cpp",'
if needle in text:
    raise SystemExit(0)

# Prefer inserting next to the other Camera*.cpp sources in libcamera_client.
markers = [
    '"CameraMetadata.cpp",',
    '"Camera.cpp",',
    '"CameraParameters2.cpp",',
]
for marker in markers:
    if marker in text:
        text = text.replace(marker, marker + "\n        " + needle, 1)
        path.write_text(text)
        raise SystemExit(0)

raise SystemExit("could not find a libcamera_client srcs insertion point")
PY
}

restore_pre_hal1_paths() {
    echo "restoring media/, services/audiopolicy/, and camera/cameraserver/ from $BACKUP_BRANCH"
    git -C "$AV_DIR" checkout "$BACKUP_BRANCH" -- media/ services/audiopolicy/ camera/cameraserver/
}

restore_camera_source_files() {
    echo "checking out CameraSource files from $CAMERA_SOURCE_COMMIT"
    git -C "$AV_DIR" fetch lineage-ul "$CAMERA_SOURCE_COMMIT" || true
    git -C "$AV_DIR" cat-file -e "${CAMERA_SOURCE_COMMIT}^{commit}" \
        || die "commit $CAMERA_SOURCE_COMMIT is not available in frameworks/av"
    git -C "$AV_DIR" checkout "$CAMERA_SOURCE_COMMIT" -- \
        media/libstagefright/CameraSource.cpp \
        media/libstagefright/CameraSourceTimeLapse.cpp \
        media/libstagefright/include/media/stagefright/CameraSource.h \
        media/libstagefright/include/media/stagefright/CameraSourceTimeLapse.h
}

patch_surface_texture_renderer() {
    local renderer="$BASE_DIR/$RENDERER_REL"
    [[ -f "$renderer" ]] || die "missing $renderer (HAL1 merge may have failed)"
    python3 - "$renderer" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
replacements = [
    ("FLIP_TYPE_HORIZONTAL : FLIP_TYPE_NONE", "FLIP_TYPE_HORIZONTAL : FLIP_TYPE_BOTH"),
    ("FLIP_TYPE_BOTH : FLIP_TYPE_VERTICAL", "FLIP_TYPE_BOTH : FLIP_TYPE_HORIZONTAL"),
]
for old, new in replacements:
    if new in text and old not in text:
        print(f"already applied: {new}")
        continue
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"expected exactly one '{old}' in {path}, found {count}")
    text = text.replace(old, new, 1)
    print(f"patched: {old} -> {new}")
path.write_text(text)
PY
}

[[ -d "$BASE_DIR" ]] || die "frameworks/base not found under $TREE"
[[ -d "$AV_DIR" ]] || die "frameworks/av not found under $TREE"
need_repo "$BASE_DIR"
need_repo "$AV_DIR"
ensure_clean_or_ours "$BASE_DIR"
ensure_clean_or_ours "$AV_DIR"

echo "LineageOS 20 tree: $TREE"

ensure_backup_branch "$BASE_DIR"
ensure_backup_branch "$AV_DIR"

ensure_ul_remote "$BASE_DIR" "$UL_BASE_URL"
merge_ul "$BASE_DIR"
revert_if_present "$BASE_DIR" "b5d27d01b3"

ensure_ul_remote "$AV_DIR" "$UL_AV_URL"
merge_ul "$AV_DIR"
revert_if_present "$AV_DIR" "ed4ee2a54c"
revert_if_present "$AV_DIR" "f3f2b82615"
ensure_camera_parameters_bp
restore_pre_hal1_paths
restore_camera_source_files
ensure_camera_parameters_bp

patch_surface_texture_renderer

echo
echo "Camera HAL1 patches applied."
echo "Backup branches: frameworks/base@$BACKUP_BRANCH and frameworks/av@$BACKUP_BRANCH"
echo "Rebuild with: lunch lineage_arm64_bvN-userdebug && m systemimage"
