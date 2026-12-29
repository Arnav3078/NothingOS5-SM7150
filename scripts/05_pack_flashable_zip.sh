#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
TOOLS_BIN="${TOOLS_BIN:-$ROOT_DIR/tools_bin}"
PATH="$TOOLS_BIN:$PATH"

BUILD_TAG="${BUILD_TAG:-v1.0-Beta}"
INCLUDE_VBMETA="${INCLUDE_VBMETA:-true}"
INCLUDE_FULL_FIRMWARE="${INCLUDE_FULL_FIRMWARE:-false}"
LP_TAG="$(cat "$DL_DIR/lostprime_tag.txt" 2>/dev/null || echo "LostPrime")"

ROOTFS="$WORK_DIR/rootfs"
IMGS_DIR="$WORK_DIR/packed_imgs"
STAGE_DIR="$WORK_DIR/zip_stage"

sudo rm -rf "$IMGS_DIR" "$STAGE_DIR"
mkdir -p "$IMGS_DIR" "$STAGE_DIR/META-INF/com/google/android" "$OUT_DIR"

echo "==> [1/5] Packing logical partitions as EROFS ($EROFS_COMPRESSION)..."
declare -A PART_SIZES
TOTAL_BYTES=0

for part in $LOGICAL_PARTITIONS; do
  src="$ROOTFS/$part"
  out_img="$IMGS_DIR/${part}.img"
  [ -d "$src" ] || { echo "ERROR: Missing rootfs dir $src" >&2; exit 1; }
  echo "    Packing $part -> ${part}.img..."
  sudo mkfs.erofs \
    -z "$EROFS_COMPRESSION" \
    -T "$EROFS_TIMESTAMP" \
    --mount-point="/$part" \
    "$out_img" \
    "$src"
  sudo fsck.erofs "$out_img" >/dev/null
  if [ "$part" = "system" ]; then
    INIT_META="$(sudo dump.erofs --path=/system/bin/init "$out_img" 2>&1 || true)"
    echo "    verify /system/bin/init: $(echo "$INIT_META" | grep -E 'Xattr size|Uid:' | tr '\n' ' ')"
    if ! echo "$INIT_META" | grep -qE 'Xattr size: [1-9]'; then
      echo "ERROR: packed system.img has NO SELinux xattrs on /system/bin/init!" >&2
      exit 1
    fi
  fi
  sz="$(stat -c %s "$out_img")"
  aligned=$(( (sz + 4095) / 4096 * 4096 ))
  if [ "$aligned" -ne "$sz" ]; then
    sudo truncate -s "$aligned" "$out_img"
  fi
  PART_SIZES["$part"]="$aligned"
  TOTAL_BYTES=$(( TOTAL_BYTES + aligned ))
  printf "    %-12s %12d bytes (%.2f MB)\n" "$part" "$aligned" "$(awk "BEGIN{print $aligned/1048576}")"
  sudo rm -rf "$src"
done

echo "    Total logical size: $TOTAL_BYTES / $SUPER_GROUP_MAX_SIZE bytes"
if [ "$TOTAL_BYTES" -gt "$SUPER_GROUP_MAX_SIZE" ]; then
  echo "ERROR: Total partition size ($TOTAL_BYTES) exceeds M51 qti_dynamic_partitions ($SUPER_GROUP_MAX_SIZE)!" >&2
  exit 1
fi

echo "==> [2/5] Generating unsparse_super_empty.img & dynamic_partitions_op_list..."
LPMAKE_ARGS=(
  --metadata-size "$SUPER_METADATA_SIZE"
  --super-name super
  --metadata-slots "$SUPER_METADATA_SLOTS"
  --device "super:${SUPER_PARTITION_SIZE}"
  --group "${SUPER_GROUP_NAME}:${SUPER_GROUP_MAX_SIZE}"
)
for part in $LOGICAL_PARTITIONS; do
  LPMAKE_ARGS+=(--partition "${part}:readonly:0:${SUPER_GROUP_NAME}")
done
LPMAKE_ARGS+=(--output "$STAGE_DIR/unsparse_super_empty.img")
lpmake "${LPMAKE_ARGS[@]}"

OP_LIST="$STAGE_DIR/dynamic_partitions_op_list"
{
  echo "# Generated for Samsung Galaxy M51 (SM-M515F / SM7150)"
  echo "remove_all_groups"
  echo "add_group ${SUPER_GROUP_NAME} ${SUPER_GROUP_MAX_SIZE}"
  for part in $LOGICAL_PARTITIONS; do
    echo "add ${part} ${SUPER_GROUP_NAME}"
  done
  for part in $LOGICAL_PARTITIONS; do
    echo "resize ${part} ${PART_SIZES[$part]}"
  done
} > "$OP_LIST"

echo "==> [3/5] Converting EROFS images -> .new.dat.br + .transfer.list..."
for part in $LOGICAL_PARTITIONS; do
  echo "    Processing $part..."
  python3 "$ROOT_DIR/tools/raw2sdat.py" "$IMGS_DIR/${part}.img" "$STAGE_DIR" "$part"
  rm -f "$IMGS_DIR/${part}.img"
  brotli -q "$BROTLI_QUALITY" -f "$STAGE_DIR/${part}.new.dat" -o "$STAGE_DIR/${part}.new.dat.br"
  rm -f "$STAGE_DIR/${part}.new.dat"
done

echo "==> [4/5] Staging kernel, update-binary, optional firmware, and updater-script..."
cp -af "$WORK_DIR/kernel_out/boot.img" "$STAGE_DIR/boot.img"
cp -af "$WORK_DIR/kernel_out/dtbo.img" "$STAGE_DIR/dtbo.img"

if [ -f "$WORK_DIR/meta/base_update-binary" ]; then
  cp -af "$WORK_DIR/meta/base_update-binary" "$STAGE_DIR/META-INF/com/google/android/update-binary"
  echo "    Using M51 LineageOS 23.2 update-binary"
elif [ -f "$WORK_DIR/meta/donor_update-binary" ]; then
  cp -af "$WORK_DIR/meta/donor_update-binary" "$STAGE_DIR/META-INF/com/google/android/update-binary"
  echo "    Using donor update-binary"
else
  echo "ERROR: No update-binary found!" >&2
  exit 1
fi
chmod 755 "$STAGE_DIR/META-INF/com/google/android/update-binary"

FW_DIR="$DL_DIR/m51_firmwares"
FW_EDIFY=""
if [ "$INCLUDE_VBMETA" = "true" ] && [ -f "$FW_DIR/vbmeta.img" ]; then
  cp -af "$FW_DIR/vbmeta.img" "$STAGE_DIR/vbmeta.img"
  FW_EDIFY+=$'ui_print("Flashing AVB-disabled vbmeta.img (flag 0x03)...");\n'
  FW_EDIFY+=$'package_extract_file("vbmeta.img", "/dev/block/by-name/vbmeta");\n'
fi

if [ "$INCLUDE_FULL_FIRMWARE" = "true" ] && [ -d "$FW_DIR" ]; then
  declare -A FW_MAP=(
    ["modem.bin"]="modem"
    ["NON-HLOS.bin"]="apnhlos"
    ["abl.elf"]="abl"
    ["aop.mbn"]="aop"
    ["apdp.mbn"]="apdp"
    ["bksecapp.mbn"]="bksecapp"
    ["cmnlib.mbn"]="cmnlib"
    ["cmnlib64.mbn"]="cmnlib64"
    ["devcfg.mbn"]="devcfg"
    ["dsp.bin"]="dsp"
    ["hyp.mbn"]="hyp"
    ["keymaster64.mbn"]="keymaster"
    ["km4.mbn"]="keymaster"
    ["msadp.mbn"]="msadp"
    ["qupv3fw.elf"]="qupfw"
    ["storsec.mbn"]="storsec"
    ["tz.mbn"]="tz"
    ["uefi_sec.mbn"]="uefisecapp"
    ["xbl.elf"]="xbl"
    ["xbl_config.elf"]="xbl_config"
  )
  for fname in "${!FW_MAP[@]}"; do
    src_fw="$FW_DIR/$fname"
    [ -f "$src_fw" ] || continue
    part_fw="${FW_MAP[$fname]}"
    mkdir -p "$STAGE_DIR/firmware"
    cp -af "$src_fw" "$STAGE_DIR/firmware/$fname"
    FW_EDIFY+="package_extract_file(\"firmware/$fname\", \"/dev/block/by-name/$part_fw\");"$'\n'
  done
fi

cat > "$STAGE_DIR/META-INF/com/google/android/updater-script" << EOF
ui_print("================================================");
ui_print("  NothingOS 5.0 (Android 17) | Galaxy M51       ");
ui_print("  Build: ${BUILD_TAG} | Kernel: LostPrime (${LP_TAG})");
ui_print("  Target: SM-M515F (SM7150 / Snapdragon 730G)   ");
ui_print("================================================");

assert(getprop("ro.product.device") == "m51" || getprop("ro.build.product") == "m51" || getprop("ro.boot.em.model") == "SM-M515F" || abort("This package is for Galaxy M51 (SM-M515F) only!"));

ui_print("Unmapping existing dynamic partitions...");
unmap_partition("system");
unmap_partition("system_ext");
unmap_partition("product");
unmap_partition("vendor");
unmap_partition("odm");

ui_print("Updating dynamic partition table (qti_dynamic_partitions)...");
assert(update_dynamic_partitions(package_extract_file("dynamic_partitions_op_list"), package_extract_file("unsparse_super_empty.img")));

ui_print("Flashing system (EROFS)...");
show_progress(0.45, 0);
block_image_update(map_partition("system"), package_extract_file("system.transfer.list"), "system.new.dat.br", "system.patch.dat") || abort("Failed to flash system!");

ui_print("Flashing system_ext (EROFS)...");
show_progress(0.15, 0);
block_image_update(map_partition("system_ext"), package_extract_file("system_ext.transfer.list"), "system_ext.new.dat.br", "system_ext.patch.dat") || abort("Failed to flash system_ext!");

ui_print("Flashing product (EROFS)...");
show_progress(0.20, 0);
block_image_update(map_partition("product"), package_extract_file("product.transfer.list"), "product.new.dat.br", "product.patch.dat") || abort("Failed to flash product!");

ui_print("Flashing vendor (Qualcomm SM7150, EROFS)...");
show_progress(0.12, 0);
block_image_update(map_partition("vendor"), package_extract_file("vendor.transfer.list"), "vendor.new.dat.br", "vendor.patch.dat") || abort("Failed to flash vendor!");

ui_print("Flashing odm (Qualcomm SM7150, EROFS)...");
show_progress(0.03, 0);
block_image_update(map_partition("odm"), package_extract_file("odm.transfer.list"), "odm.new.dat.br", "odm.patch.dat") || abort("Failed to flash odm!");

ui_print("Flashing kurtnettle LostPrime boot.img & dtbo.img...");
show_progress(0.05, 0);
package_extract_file("boot.img", "/dev/block/by-name/boot");
package_extract_file("dtbo.img", "/dev/block/by-name/dtbo");

${FW_EDIFY}
ui_print("Clearing stale caches...");
delete_recursive("/data/dalvik-cache");
delete_recursive("/data/resource-cache");
delete_recursive("/data/system/package_cache");
delete("/data/system/display-manager-state.xml");
delete("/data/system/display-manager-state-v2.xml");
delete_recursive("/metadata/bootstat");

ui_print("================================================");
ui_print(" Done! Format Data (yes) -> Reboot System.      ");
ui_print(" Note: Your custom recovery was NOT modified.   ");
ui_print("================================================");
set_progress(1.000000);
EOF

ZIP_NAME="NothingOS5_M515F_${BUILD_TAG}_${LP_TAG}.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"

echo "==> [5/5] Creating flashable zip (STORE mode): $ZIP_NAME..."
(cd "$STAGE_DIR" && zip -0 -r -q "$ZIP_PATH" .)
rm -rf "$STAGE_DIR" "$IMGS_DIR"

ZIP_SHA="$(sha256sum "$ZIP_PATH" | awk '{print $1}')"
echo "$ZIP_SHA  $ZIP_NAME" > "${ZIP_PATH}.sha256"
ls -lh "$ZIP_PATH"
echo "SHA256: $ZIP_SHA"
