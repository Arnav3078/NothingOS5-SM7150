#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
TOOLS_BIN="${TOOLS_BIN:-$ROOT_DIR/tools_bin}"
PATH="$TOOLS_BIN:$PATH"

DONOR_ZIP="$DL_DIR/donor_nothingos5_a32.zip"
BASE_ZIP="$DL_DIR/base_m51_los.zip"

sudo rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/donor_raw" "$WORK_DIR/base_raw" "$WORK_DIR/meta" "$WORK_DIR/rootfs" "$WORK_DIR/tmp"
export TMPDIR="$WORK_DIR/tmp"

extract_erofs_or_ext4() {
  local img="$1"
  local dst="$2"
  local part="$3"
  sudo rm -rf "$dst"
  mkdir -p "$dst"

  local magic
  magic="$(python3 -c '
import struct, sys
with open(sys.argv[1], "rb") as f:
    f.seek(1024)
    erofs = struct.unpack("<I", f.read(4))[0]
    f.seek(1024 + 0x38)
    ext4 = struct.unpack("<H", f.read(2))[0]
print("erofs" if erofs == 0xE0F5E1E2 else ("ext4" if ext4 == 0xEF53 else "unknown"))
' "$img")"

  if [ "$magic" = "erofs" ]; then
    echo "    Extracting EROFS $part.img -> $dst (preserving SELinux xattrs via kernel loop mount)..."
    sudo modprobe erofs || true
    local mnt
    mnt="$(mktemp -d)"
    if sudo mount -t erofs -o ro,loop "$img" "$mnt"; then
      sudo cp -a --preserve=all "$mnt/." "$dst/"
      sudo umount "$mnt"
      rmdir "$mnt"
    else
      rmdir "$mnt"
      echo "    WARN: kernel erofs mount failed; falling back to fsck.erofs..."
      sudo fsck.erofs --extract="$dst" --overwrite --preserve "$img"
    fi
  elif [ "$magic" = "ext4" ]; then
    echo "    Extracting EXT4 $part.img -> $dst (preserving SELinux xattrs)..."
    local mnt
    mnt="$(mktemp -d)"
    sudo mount -o ro,loop "$img" "$mnt"
    sudo cp -a --preserve=all "$mnt/." "$dst/"
    sudo umount "$mnt"
    rmdir "$mnt"
  else
    echo "ERROR: Unknown filesystem in $img (magic=$magic)" >&2
    exit 1
  fi
}

echo "==> [1/2] Extracting NothingOS 5.0 donor super.img -> system, system_ext, product..."
unzip -oq "$DONOR_ZIP" "META-INF/com/google/android/update-binary" -d "$WORK_DIR/meta/donor_mb" || true
if [ -f "$WORK_DIR/meta/donor_mb/META-INF/com/google/android/update-binary" ]; then
  mv -f "$WORK_DIR/meta/donor_mb/META-INF/com/google/android/update-binary" "$WORK_DIR/meta/donor_update-binary"
fi
rm -rf "$WORK_DIR/meta/donor_mb"

SUP_TMP="$WORK_DIR/donor_raw/super_unpack"
mkdir -p "$SUP_TMP"
unzip -oq "$DONOR_ZIP" "super.new.dat.br" "super.transfer.list" -d "$SUP_TMP"
echo "    Decompressing super.new.dat.br..."
brotli -d -o "$SUP_TMP/super.new.dat" "$SUP_TMP/super.new.dat.br"
rm -f "$SUP_TMP/super.new.dat.br"
echo "    Converting super.new.dat -> super.img..."
python3 "$ROOT_DIR/tools/sdat2img.py" "$SUP_TMP/super.transfer.list" "$SUP_TMP/super.new.dat" "$SUP_TMP/super.img"
rm -f "$SUP_TMP/super.new.dat" "$SUP_TMP/super.transfer.list"

echo "    Unpacking logical partitions from super.img..."
lpunpack "$SUP_TMP/super.img" "$WORK_DIR/donor_raw"
rm -f "$SUP_TMP/super.img"
rmdir "$SUP_TMP" 2>/dev/null || true

# Discard MediaTek A325F vendor & odm immediately
rm -f "$WORK_DIR/donor_raw/vendor.img" "$WORK_DIR/donor_raw/odm.img"

for part in $DONOR_PARTITIONS; do
  img="$WORK_DIR/donor_raw/${part}.img"
  [ -f "$img" ] || { echo "ERROR: Missing donor partition $img" >&2; exit 1; }
  extract_erofs_or_ext4 "$img" "$WORK_DIR/rootfs/${part}" "$part"
  rm -f "$img"
done

echo "==> [2/2] Extracting M51 Qualcomm base (vendor, odm, boot.img, netbpfload)..."
unzip -oq "$BASE_ZIP" "boot.img" -d "$WORK_DIR/meta"
mv -f "$WORK_DIR/meta/boot.img" "$WORK_DIR/meta/base_boot.img"
unzip -oq "$BASE_ZIP" "META-INF/com/google/android/update-binary" -d "$WORK_DIR/meta/los_mb" || true
if [ -f "$WORK_DIR/meta/los_mb/META-INF/com/google/android/update-binary" ]; then
  cp -f "$WORK_DIR/meta/los_mb/META-INF/com/google/android/update-binary" "$WORK_DIR/meta/base_update-binary"
fi
rm -rf "$WORK_DIR/meta/los_mb"

for part in $BASE_PARTITIONS system; do
  img="$WORK_DIR/base_raw/${part}.img"
  tmp_d="$(mktemp -d)"
  unzip -oq "$BASE_ZIP" "${part}.new.dat.br" "${part}.transfer.list" -d "$tmp_d"
  brotli -d -o "$tmp_d/${part}.new.dat" "$tmp_d/${part}.new.dat.br"
  rm -f "$tmp_d/${part}.new.dat.br"
  python3 "$ROOT_DIR/tools/sdat2img.py" "$tmp_d/${part}.transfer.list" "$tmp_d/${part}.new.dat" "$img"
  rm -rf "$tmp_d"

  mnt="$(mktemp -d)"
  sudo mount -o ro,loop "$img" "$mnt"
  if [ "$part" = "system" ]; then
    t_apex="$(sudo find "$mnt" -maxdepth 4 \( -name 'com.android.tethering.capex' -o -name 'com.android.tethering.apex' \) | head -n1 || true)"
    if [ -n "$t_apex" ]; then
      atmp="$(mktemp -d)"
      inner="$t_apex"
      if [[ "$t_apex" == *.capex ]]; then
        sudo unzip -oq "$t_apex" original_apex -d "$atmp"
        inner="$atmp/original_apex"
      fi
      sudo unzip -oq "$inner" apex_payload.img -d "$atmp"
      amnt="$(mktemp -d)"
      sudo mount -o ro,loop "$atmp/apex_payload.img" "$amnt"
      sudo cp -a "$amnt/bin/netbpfload" "$WORK_DIR/meta/los_netbpfload"
      sudo umount "$amnt"
      rmdir "$amnt"
      sudo rm -rf "$atmp"
      echo "    Extracted LineageOS 23.2 netbpfload -> meta/los_netbpfload"
    fi
  else
    dst="$WORK_DIR/rootfs/${part}"
    sudo rm -rf "$dst"
    mkdir -p "$dst"
    sudo cp -a --preserve=all "$mnt/." "$dst/"
  fi
  sudo umount "$mnt"
  rmdir "$mnt"
  rm -f "$img"
done

if command -v getfattr >/dev/null 2>&1; then
  INIT_LABEL="$(sudo getfattr --only-values -n security.selinux "$WORK_DIR/rootfs/system/system/bin/init" 2>/dev/null | tr -d '\0' || true)"
  echo "    /system/bin/init security.selinux = '${INIT_LABEL:-MISSING}'"
  if [ -z "$INIT_LABEL" ]; then
    echo "ERROR: security.selinux xattr missing on /system/bin/init!" >&2
    exit 1
  fi
fi

sudo rm -rf "$WORK_DIR/donor_raw" "$WORK_DIR/base_raw"
rm -f "$DONOR_ZIP" "$BASE_ZIP"
echo "==> Partition extraction complete!"
