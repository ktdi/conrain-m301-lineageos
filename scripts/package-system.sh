#!/usr/bin/env bash
# Trim, patch, and shrink a LineageOS 20 GSI system image for the Conrain M301.
#
# Usage:
#   sudo ./scripts/package-system.sh [options] <built_system.img> <stock_vendor.bin> <output_system.img>
#
# Options:
#   --secilc <path>     secilc binary used to compile the combined CIL set
#   --no-audio-boost    leave speaker PGA at the stock 12 dB table
#
# The M301 system partition limit is 1920991232 bytes.

set -euo pipefail

SYSTEM_LIMIT=1920991232
EXPAND_MB=512
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
NO_TELEPHONY_XML="$REPO_ROOT/configs/m301-no-telephony.xml"
AUDIO_RC="$REPO_ROOT/configs/m301_audio.rc"

SECILC=""
AUDIO_BOOST=1
POSITIONAL=()

die() {
    echo "error: $*" >&2
    exit 1
}

usage() {
    sed -n '2,12p' "$0" | sed 's/^# \?//'
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --secilc)
            [[ $# -ge 2 ]] || die "--secilc requires a path"
            SECILC="$2"
            shift 2
            ;;
        --no-audio-boost)
            AUDIO_BOOST=0
            shift
            ;;
        -h|--help)
            usage
            ;;
        --)
            shift
            POSITIONAL+=("$@")
            break
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

[[ ${#POSITIONAL[@]} -eq 3 ]] || usage

BUILT_SYSTEM="${POSITIONAL[0]}"
STOCK_VENDOR="${POSITIONAL[1]}"
OUTPUT_SYSTEM="${POSITIONAL[2]}"

[[ -f "$BUILT_SYSTEM" ]] || die "built system image not found: $BUILT_SYSTEM"
[[ -f "$STOCK_VENDOR" ]] || die "stock vendor image not found: $STOCK_VENDOR"
[[ -f "$NO_TELEPHONY_XML" ]] || die "missing $NO_TELEPHONY_XML"
[[ -f "$AUDIO_RC" ]] || die "missing $AUDIO_RC"
[[ "$(id -u)" -eq 0 ]] || die "package-system.sh must run as root (loop mounts)"

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

need_cmd cp
need_cmd truncate
need_cmd resize2fs
need_cmd e2fsck
need_cmd dumpe2fs
need_cmd mount
need_cmd umount
need_cmd python3
need_cmd awk
need_cmd find
need_cmd rm
need_cmd mkdir
need_cmd grep
need_cmd sed

WORKDIR="$(mktemp -d /tmp/m301-package-system.XXXXXX)"
SYS_MNT="$WORKDIR/system"
VENDOR_MNT="$WORKDIR/vendor"
mkdir -p "$SYS_MNT" "$VENDOR_MNT"

cleanup() {
    local status=$?
    if mountpoint -q "$SYS_MNT" 2>/dev/null; then
        umount "$SYS_MNT" || umount -l "$SYS_MNT" || true
    fi
    if mountpoint -q "$VENDOR_MNT" 2>/dev/null; then
        umount "$VENDOR_MNT" || umount -l "$VENDOR_MNT" || true
    fi
    rm -rf "$WORKDIR"
    return "$status"
}
trap cleanup EXIT

is_sparse_image() {
    python3 - "$1" <<'PY'
import sys
from pathlib import Path
data = Path(sys.argv[1]).read_bytes()[:4]
# ANDROID sparse magic 0xed26ff3a little-endian
sys.exit(0 if data == b"\x3a\xff\x26\xed" else 1)
PY
}

copy_built_image() {
    mkdir -p "$(dirname "$OUTPUT_SYSTEM")"
    if is_sparse_image "$BUILT_SYSTEM"; then
        need_cmd simg2img
        echo "converting sparse built image to raw ext4"
        simg2img "$BUILT_SYSTEM" "$OUTPUT_SYSTEM"
    else
        cp -f "$BUILT_SYSTEM" "$OUTPUT_SYSTEM"
    fi
}

expand_image() {
    echo "expanding $OUTPUT_SYSTEM by +${EXPAND_MB}M"
    truncate -s "+${EXPAND_MB}M" "$OUTPUT_SYSTEM"
    resize2fs "$OUTPUT_SYSTEM"
    e2fsck -fy -E unshare_blocks "$OUTPUT_SYSTEM" || {
        local rc=$?
        # e2fsck returns 1 when filesystem errors were corrected
        [[ $rc -eq 1 ]] || die "e2fsck failed while expanding (exit $rc)"
    }
}

detect_system_root() {
    if [[ -f "$SYS_MNT/system/build.prop" || -d "$SYS_MNT/system/etc" ]]; then
        SYS_ROOT="$SYS_MNT"
        SYS_PREFIX="system"
    elif [[ -f "$SYS_MNT/build.prop" || -d "$SYS_MNT/etc" ]]; then
        SYS_ROOT="$SYS_MNT"
        SYS_PREFIX=""
    else
        die "mounted system image does not look like an Android system filesystem"
    fi
}

sys_path() {
    local rel="$1"
    if [[ -n "$SYS_PREFIX" ]]; then
        printf '%s/%s/%s\n' "$SYS_ROOT" "$SYS_PREFIX" "$rel"
    else
        printf '%s/%s\n' "$SYS_ROOT" "$rel"
    fi
}

detect_vendor_root() {
    if [[ -f "$VENDOR_MNT/etc/selinux/vendor_sepolicy.cil" || -d "$VENDOR_MNT/etc" ]]; then
        VENDOR_ROOT="$VENDOR_MNT"
    elif [[ -f "$VENDOR_MNT/vendor/etc/selinux/vendor_sepolicy.cil" || -d "$VENDOR_MNT/vendor/etc" ]]; then
        VENDOR_ROOT="$VENDOR_MNT/vendor"
    else
        die "mounted vendor image does not look like an Android vendor filesystem"
    fi
}

set_system_file_meta() {
    local path="$1"
    chown 0:0 "$path"
    chmod 0644 "$path"
    if ! chcon u:object_r:system_file:s0 "$path" 2>/dev/null; then
        if command -v setfattr >/dev/null 2>&1; then
            setfattr -n security.selinux -v "u:object_r:system_file:s0" "$path" 2>/dev/null \
                || echo "warning: could not set SELinux context on $path"
        else
            echo "warning: could not set SELinux context on $path"
        fi
    fi
}

remove_path() {
    local path="$1"
    if [[ -e "$path" || -L "$path" ]]; then
        echo "removing $path"
        rm -rf "$path"
    fi
}

remove_unused_vndk_apexes() {
    local apex_dir
    apex_dir="$(sys_path system_ext/apex)"
    [[ -d "$apex_dir" ]] || return 0
    local ver
    for ver in 27 29 30 31 32; do
        local match
        shopt -s nullglob
        for match in "$apex_dir"/com.android.vndk.v${ver}*; do
            remove_path "$match"
        done
        shopt -u nullglob
    done
}

remove_duplicate_apexes() {
    local dir
    for dir in "$(sys_path apex)" "$(sys_path system_ext/apex)"; do
        [[ -d "$dir" ]] || continue
        local apex
        shopt -s nullglob
        for apex in "$dir"/*.apex; do
            local stem="${apex%.apex}"
            if [[ -f "${stem}.capex" ]]; then
                remove_path "${stem}.capex"
            fi
        done
        shopt -u nullglob
    done

    local sys_apex sys_ext_apex
    sys_apex="$(sys_path apex)"
    sys_ext_apex="$(sys_path system_ext/apex)"
    if [[ -d "$sys_apex" && -d "$sys_ext_apex" ]]; then
        local file
        shopt -s nullglob
        for file in "$sys_apex"/*.apex "$sys_apex"/*.capex; do
            local base
            base="$(basename "$file")"
            if [[ -e "$sys_ext_apex/$base" ]]; then
                remove_path "$sys_ext_apex/$base"
            fi
        done
        shopt -u nullglob
    fi
}

remove_unwanted_apps() {
    local rel
    for rel in \
        product/app/Jelly \
        product/app/Messaging \
        product/app/messaging \
        product/app/Seedvault \
        product/app/PhotoTable \
        product/app/LiveWallpapersPicker \
        product/priv-app/Dialer \
        system_ext/priv-app/EmergencyInfo \
        app/PrintSpooler \
        app/BuiltInPrintService \
        app/NfcNci \
        app/Stk \
        app/BasicDreams \
        priv-app/CellBroadcastLegacyApp
    do
        remove_path "$(sys_path "$rel")"
    done
}

disable_telephony() {
    remove_path "$(sys_path etc/permissions/android.hardware.telephony.gsm.xml)"
    remove_path "$(sys_path etc/permissions/android.hardware.telephony.ims.xml)"

    local dest
    dest="$(sys_path etc/permissions/m301-no-telephony.xml)"
    mkdir -p "$(dirname "$dest")"
    cp -f "$NO_TELEPHONY_XML" "$dest"
    set_system_file_meta "$dest"

    local prop
    prop="$(sys_path build.prop)"
    [[ -f "$prop" ]] || die "missing $prop"
    if ! grep -qx 'ro.radio.noril=yes' "$prop"; then
        printf '\nro.radio.noril=yes\n' >> "$prop"
        echo "appended ro.radio.noril=yes to build.prop"
    fi
}

fix_usb_adb() {
    local prop
    prop="$(sys_path build.prop)"
    if ! grep -qx 'sys.usb.ffs.aio_compat=1' "$prop"; then
        printf '\nsys.usb.ffs.aio_compat=1\n' >> "$prop"
        echo "appended sys.usb.ffs.aio_compat=1 to build.prop"
    fi
}

fix_fast_boot() {
    local initrc
    initrc="$(sys_path etc/init/hw/init.rc)"
    [[ -f "$initrc" ]] || die "missing $initrc"
    if grep -qE '^[[:space:]]*exec_start[[:space:]]+boringssl_self_test' "$initrc"; then
        sed -i -E 's/^([[:space:]]*)exec_start[[:space:]]+boringssl_self_test/\1# exec_start boringssl_self_test/' "$initrc"
        echo "commented out exec_start boringssl_self_test"
    elif grep -qE '^[[:space:]]*#[[:space:]]*exec_start[[:space:]]+boringssl_self_test' "$initrc"; then
        echo "boringssl_self_test already commented out"
    else
        die "exec_start boringssl_self_test not found in $initrc"
    fi
}

find_cil() {
    local name="$1"
    local candidate
    for candidate in \
        "$(sys_path "etc/selinux/$name")" \
        "$(sys_path "system_ext/etc/selinux/$name")" \
        "$(sys_path "product/etc/selinux/$name")"
    do
        if [[ -f "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

strip_colliding_genfscon() {
    local vendor_cil="$VENDOR_ROOT/etc/selinux/vendor_sepolicy.cil"
    [[ -f "$vendor_cil" ]] || die "missing $vendor_cil"

    local plat_cil system_ext_cil product_cil
    plat_cil="$(find_cil plat_sepolicy.cil)" || die "plat_sepolicy.cil not found"
    system_ext_cil="$(find_cil system_ext_sepolicy.cil)" || die "system_ext_sepolicy.cil not found"
    product_cil="$(find_cil product_sepolicy.cil)" || die "product_sepolicy.cil not found"

    python3 - "$vendor_cil" "$plat_cil" "$system_ext_cil" "$product_cil" <<'PY'
import pathlib
import sys

vendor_path = pathlib.Path(sys.argv[1])
targets = [pathlib.Path(p) for p in sys.argv[2:]]


def extract_genfscon_forms(text: str):
    forms = []
    i = 0
    n = len(text)
    while True:
        start = text.find("(genfscon", i)
        if start < 0:
            break
        depth = 0
        j = start
        while j < n:
            ch = text[j]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    j += 1
                    break
            j += 1
        else:
            raise SystemExit(f"unterminated genfscon form in CIL near offset {start}")
        forms.append((start, j, text[start:j]))
        i = j
    return forms


def genfscon_key(form: str):
    # (genfscon <fs> <path> ...)
    inner = form.strip()
    if not inner.startswith("(genfscon"):
        return None
    body = inner[len("(genfscon"):].strip()
    parts = body.split(None, 2)
    if len(parts) < 2:
        return None
    fs = parts[0]
    path = parts[1]
    return (fs, path)


vendor_keys = set()
for _, _, form in extract_genfscon_forms(vendor_path.read_text(errors="replace")):
    key = genfscon_key(form)
    if key:
        vendor_keys.add(key)

print(f"vendor genfscon pairs: {len(vendor_keys)}")

for path in targets:
    text = path.read_text(errors="replace")
    forms = extract_genfscon_forms(text)
    removed = 0
    # Remove from the end so offsets stay valid.
    for start, end, form in reversed(forms):
        key = genfscon_key(form)
        if key and key in vendor_keys:
            # Drop the form and a single trailing newline if present.
            cut_end = end
            if cut_end < len(text) and text[cut_end] == "\n":
                cut_end += 1
            text = text[:start] + text[cut_end:]
            removed += 1
    if removed:
        path.write_text(text)
    print(f"{path.name}: stripped {removed} colliding genfscon rule(s)")
PY
}

resolve_secilc() {
    if [[ -n "$SECILC" ]]; then
        [[ -x "$SECILC" ]] || die "secilc is not executable: $SECILC"
        return
    fi
    if command -v secilc >/dev/null 2>&1; then
        SECILC="$(command -v secilc)"
        return
    fi
    local candidate
    for candidate in \
        "$REPO_ROOT/out/host/linux-x86/bin/secilc" \
        "${ANDROID_BUILD_TOP:-}/out/host/linux-x86/bin/secilc" \
        "${OUT:-}/../host/linux-x86/bin/secilc"
    do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            SECILC="$candidate"
            return
        fi
    done
    SECILC=""
}

compile_combined_cil() {
    resolve_secilc
    if [[ -z "$SECILC" ]]; then
        echo "secilc not provided or found; skipping combined CIL compile"
        return
    fi

    local plat_cil system_ext_cil product_cil vendor_cil
    plat_cil="$(find_cil plat_sepolicy.cil)"
    system_ext_cil="$(find_cil system_ext_sepolicy.cil)"
    product_cil="$(find_cil product_sepolicy.cil)"
    vendor_cil="$VENDOR_ROOT/etc/selinux/vendor_sepolicy.cil"

    local cil_files=("$plat_cil")
    local extra
    for extra in \
        "$(sys_path etc/selinux/plat_pub_versioned.cil)" \
        "$system_ext_cil" \
        "$product_cil"
    do
        [[ -f "$extra" ]] && cil_files+=("$extra")
    done

    local mapping
    for mapping in \
        "$(sys_path etc/selinux/mapping/28.0.cil)" \
        "$(sys_path system_ext/etc/selinux/mapping/28.0.cil)" \
        "$(sys_path product/etc/selinux/mapping/28.0.cil)" \
        "$VENDOR_ROOT/etc/selinux/mapping/28.0.cil" \
        "$VENDOR_ROOT/etc/selinux/plat_pub_versioned.cil"
    do
        [[ -f "$mapping" ]] && cil_files+=("$mapping")
    done
    cil_files+=("$vendor_cil")

    local out_bin="$WORKDIR/combined.sepolicy"
    echo "compiling combined CIL with $SECILC"
    "$SECILC" -m -M true -G -N -c 30 -o "$out_bin" -f /dev/null "${cil_files[@]}"
    local rc=$?
    [[ $rc -eq 0 ]] || die "secilc exited $rc"
    echo "secilc compile succeeded"
}

apply_speaker_boost() {
    if [[ "$AUDIO_BOOST" -eq 0 ]]; then
        echo "speaker boost disabled (--no-audio-boost)"
        return
    fi

    local src="$VENDOR_ROOT/etc/audio_param/PlaybackVolAna_AudioParam.xml"
    [[ -f "$src" ]] || die "missing $src"

    local dest
    dest="$(sys_path etc/m301_PlaybackVolAna_AudioParam.xml)"
    mkdir -p "$(dirname "$dest")"

    python3 - "$src" "$dest" <<'PY'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1])
dest = Path(sys.argv[2])
text = src.read_text(errors="replace")

# Restrict replacements to param_id="0" and param_id="1" regions.
pattern = re.compile(
    r'(param_id="(?:0|1)"[^>]*speaker_pga="10"|speaker_pga="10"[^>]*param_id="(?:0|1)")'
)

def repl(match: re.Match[str]) -> str:
    return match.group(0).replace('speaker_pga="10"', 'speaker_pga="15"')

new_text, count = pattern.subn(repl, text)

if count == 0:
    # Fallback: walk param_id blocks and replace the first speaker_pga="10"
    # that belongs to param_id 0 or 1.
    pieces = []
    last = 0
    replacements = 0
    for match in re.finditer(r'param_id="([01])"', text):
        start = match.start()
        next_id = re.search(r'param_id="', text[match.end():])
        end = match.end() + next_id.start() if next_id else len(text)
        block = text[start:end]
        if 'speaker_pga="10"' in block:
            block = block.replace('speaker_pga="10"', 'speaker_pga="15"', 1)
            replacements += 1
        pieces.append(text[last:start])
        pieces.append(block)
        last = end
    pieces.append(text[last:])
    new_text = "".join(pieces)
    count = replacements

if count < 1:
    raise SystemExit(
        'speaker_pga="10" was not replaced for param_id="0"/"1" '
        f"in {src}"
    )

if 'speaker_pga="15"' not in new_text:
    raise SystemExit("speaker PGA boost verification failed")

dest.write_text(new_text)
print(f"updated speaker_pga 10 -> 15 in {count} param_id 0/1 block(s)")
PY

    set_system_file_meta "$dest"

    local rc_dest
    rc_dest="$(sys_path etc/init/m301_audio.rc)"
    mkdir -p "$(dirname "$rc_dest")"
    cp -f "$AUDIO_RC" "$rc_dest"
    set_system_file_meta "$rc_dest"
    echo "installed speaker boost bind-mount rc"
}

shrink_and_verify() {
    echo "shrinking $OUTPUT_SYSTEM"
    e2fsck -fy "$OUTPUT_SYSTEM" || {
        local rc=$?
        [[ $rc -eq 1 ]] || die "e2fsck -fy failed (exit $rc)"
    }
    resize2fs -M "$OUTPUT_SYSTEM"

    local block_size block_count final
    block_size="$(dumpe2fs -h "$OUTPUT_SYSTEM" 2>/dev/null | awk -F: '/Block size:/ {gsub(/ /,"",$2); print $2}')"
    block_count="$(dumpe2fs -h "$OUTPUT_SYSTEM" 2>/dev/null | awk -F: '/Block count:/ {gsub(/ /,"",$2); print $2}')"
    [[ -n "$block_size" && -n "$block_count" ]] || die "could not read ext4 block geometry"
    final=$((block_size * block_count))
    truncate -s "$final" "$OUTPUT_SYSTEM"

    e2fsck -fn "$OUTPUT_SYSTEM"

    local file_size
    file_size="$(stat -c '%s' "$OUTPUT_SYSTEM")"
    echo "final image size: $file_size bytes (filesystem ${final} bytes)"
    echo "system partition limit: $SYSTEM_LIMIT bytes"
    if (( file_size > SYSTEM_LIMIT )); then
        die "packaged system image is $file_size bytes; limit is $SYSTEM_LIMIT"
    fi
    echo "headroom: $((SYSTEM_LIMIT - file_size)) bytes"
}

echo "built system : $BUILT_SYSTEM"
echo "stock vendor : $STOCK_VENDOR"
echo "output image : $OUTPUT_SYSTEM"

copy_built_image
expand_image

mount -o loop,rw "$OUTPUT_SYSTEM" "$SYS_MNT"
mount -o loop,ro "$STOCK_VENDOR" "$VENDOR_MNT"
detect_system_root
detect_vendor_root

remove_unused_vndk_apexes
remove_duplicate_apexes
remove_unwanted_apps
disable_telephony
fix_usb_adb
fix_fast_boot
strip_colliding_genfscon
compile_combined_cil
apply_speaker_boost

sync
umount "$SYS_MNT"
umount "$VENDOR_MNT"

shrink_and_verify
echo "packaged $OUTPUT_SYSTEM"
