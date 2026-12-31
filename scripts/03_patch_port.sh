#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
ROOTFS="$WORK_DIR/rootfs"
SELINUX_MODE="${SELINUX_MODE:-permissive}"
ENABLE_ADB_DEBUG="${ENABLE_ADB_DEBUG:-true}"

set_prop_file() {
  local prop_file="$1"
  local patch_file="$2"
  [ -f "$prop_file" ] || { echo "WARN: Missing prop file $prop_file" >&2; return 0; }
  echo "    Applying $(basename "$patch_file") -> ${prop_file#$ROOTFS}"
  sudo python3 - "$prop_file" "$patch_file" << 'PY'
import sys

target_path, patch_path = sys.argv[1], sys.argv[2]
with open(target_path, "r", encoding="utf-8", errors="ignore") as f:
    lines = f.read().splitlines()

updates = {}
order = []
with open(patch_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        if k not in updates:
            order.append(k)
        updates[k] = v

seen = set()
new_lines = []
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        k = stripped.split("=", 1)[0].strip()
        if k in updates:
            if k not in seen:
                new_lines.append(f"{k}={updates[k]}")
                seen.add(k)
            continue
    new_lines.append(line)

missing = [k for k in order if k not in seen]
if missing:
    new_lines.append("")
    new_lines.append("# NothingOS 5.0 SM7150 (Galaxy M51) overrides")
    for k in missing:
        new_lines.append(f"{k}={updates[k]}")

with open(target_path, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(new_lines) + "\n")
PY
}

set_single_prop() {
  local prop_file="$1"
  local key="$2"
  local val="$3"
  local tmp
  tmp="$(mktemp)"
  echo "${key}=${val}" > "$tmp"
  set_prop_file "$prop_file" "$tmp"
  rm -f "$tmp"
}

echo "==> [1/7] Applying M51 Qualcomm build.prop overrides..."
SYS_PROP="$ROOTFS/system/system/build.prop"
SYSEXT_PROP="$ROOTFS/system_ext/etc/build.prop"
PROD_PROP="$ROOTFS/product/etc/build.prop"
VEND_PROP="$ROOTFS/vendor/build.prop"

set_prop_file "$SYS_PROP" "$ROOT_DIR/patches/props/system.prop"
set_prop_file "$SYSEXT_PROP" "$ROOT_DIR/patches/props/system_ext.prop"
set_prop_file "$PROD_PROP" "$ROOT_DIR/patches/props/product.prop"
set_prop_file "$VEND_PROP" "$ROOT_DIR/patches/props/vendor.prop"

if [ "$ENABLE_ADB_DEBUG" = "true" ]; then
  echo "    Enabling bringup ADB debugging (ro.adb.secure=0, mtp,adb)..."
  set_single_prop "$SYS_PROP" "ro.adb.secure" "0"
  set_single_prop "$SYS_PROP" "persist.sys.usb.config" "mtp,adb"
  set_single_prop "$VEND_PROP" "ro.adb.secure" "0"
  set_single_prop "$VEND_PROP" "persist.sys.usb.config" "mtp,adb"
else
  set_single_prop "$SYS_PROP" "ro.adb.secure" "1"
  set_single_prop "$SYS_PROP" "persist.sys.usb.config" "mtp"
fi

echo "==> [2/7] Removing conflicting SM-A325F/MediaTek overlays..."
if [ -d "$ROOTFS/product/overlay" ]; then
  while IFS= read -r line; do
    line="${line%%#*}"
    line="$(echo "$line" | xargs)"
    [ -z "$line" ] && continue
    for ovl_dir in "$ROOTFS/product/overlay" "$ROOTFS/system/product/overlay"; do
      if [ -e "$ovl_dir/$line" ]; then
        echo "    Removing ${ovl_dir#$ROOTFS}/$line"
        sudo rm -rf "$ovl_dir/$line"
      fi
    done
  done < "$ROOT_DIR/patches/overlays_remove.txt"
fi

echo "==> [3/7] Patching vendor fstab(s) for EROFS + logical system_ext + AVB disabled..."
sudo python3 - "$ROOTFS/vendor/etc" << 'PY'
import glob, os, re, sys

etc_dir = sys.argv[1]
fstabs = sorted(glob.glob(os.path.join(etc_dir, "fstab.*")))
if not fstabs:
    print(f"ERROR: No fstab.* found in {etc_dir}", file=sys.stderr)
    sys.exit(1)

logical_parts = ["system", "system_ext", "product", "vendor", "odm"]

for path in fstabs:
    if path.endswith(".postinstall"):
        continue
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        lines = f.read().splitlines()

    changed = False
    out = []
    has_erofs = set()
    has_logical = set()

    for line in lines:
        s = line.strip()
        if s and not s.startswith("#"):
            cols = re.split(r"\s+", s)
            if len(cols) >= 5 and cols[0] in logical_parts and "logical" in cols[4]:
                part, mnt, fstype, flags, mgr = cols[0], cols[1], cols[2], cols[3], cols[4]
                has_logical.add(part)
                mgr_parts = [
                    p for p in mgr.split(",")
                    if p and not p.startswith("avb=") and p != "avb" and not p.startswith("avb_keys=")
                ]
                new_mgr = ",".join(mgr_parts)
                if new_mgr != mgr:
                    line = f"{part}\t{mnt}\t{fstype}\t{flags}\t{new_mgr}"
                    changed = True
                if fstype == "erofs":
                    has_erofs.add(part)
                out.append(line)
                if fstype == "ext4" and part not in has_erofs:
                    out.append(f"{part}\t{mnt}\terofs\tro\t{new_mgr}")
                    has_erofs.add(part)
                    changed = True
                continue
        out.append(line)

    dedup = []
    seen_erofs = set()
    for line in out:
        s = line.strip()
        if s and not s.startswith("#"):
            cols = re.split(r"\s+", s)
            if len(cols) >= 5 and cols[0] in logical_parts and cols[2] == "erofs":
                if cols[0] in seen_erofs:
                    continue
                seen_erofs.add(cols[0])
        dedup.append(line)

    if changed:
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(dedup) + "\n")
        print(f"    Patched {path} (logical={sorted(has_logical)}, erofs={sorted(seen_erofs)})")
    else:
        print(f"    Unchanged {path}")
PY

echo "==> [4/7] Checking vendor/etc/ueventd.rc and Qualcomm device nodes..."
if [ ! -f "$ROOTFS/vendor/etc/ueventd.rc" ] && [ -f "$ROOTFS/vendor/ueventd.rc" ]; then
  sudo cp -a "$ROOTFS/vendor/ueventd.rc" "$ROOTFS/vendor/etc/ueventd.rc"
  echo "    Copied /vendor/ueventd.rc -> /vendor/etc/ueventd.rc"
fi
SYS_UEVENTD="$ROOTFS/system/system/etc/ueventd.rc"
if [ -f "$SYS_UEVENTD" ]; then
  if ! sudo grep -q "/dev/kgsl-3d0" "$SYS_UEVENTD"; then
    echo "    Adding Qualcomm core device node permissions to /system/etc/ueventd.rc..."
    sudo tee -a "$SYS_UEVENTD" >/dev/null << 'UEOF'

# Qualcomm SM7150 Core Hardware Nodes (NothingOS 5.0 M51 port)
/dev/kgsl                 0666   system     system
/dev/kgsl-3d0             0666   system     graphics
/dev/ion                  0664   system     system
/dev/qseecom              0660   system     drmrpc
/dev/adsprpc-smd          0664   system     system
/dev/adsprpc-smd-secure   0664   system     system
/dev/msm_rotator          0660   system     graphics
/dev/hw_random            0660   system     system
/dev/media*               0660   system     camera
/dev/v4l-subdev*          0660   system     camera
/dev/video*               0660   system     camera
UEOF
  fi
fi

echo "==> [5/7] Checking SELinux policy version compatibility..."
VENDOR_SE_VER_FILE="$ROOTFS/vendor/etc/selinux/plat_sepolicy_vers.txt"
if [ -f "$VENDOR_SE_VER_FILE" ]; then
  VENDOR_SE_VER="$(head -n 1 "$VENDOR_SE_VER_FILE" | tr -d '[:space:]')"
  echo "    M51 vendor plat_sepolicy_vers = $VENDOR_SE_VER"
  for part_map in \
    "$ROOTFS/system/system/etc/selinux/mapping" \
    "$ROOTFS/system_ext/etc/selinux/mapping" \
    "$ROOTFS/product/etc/selinux/mapping"; do
    if [ -d "$part_map" ]; then
      if [ -f "$part_map/${VENDOR_SE_VER}.cil" ]; then
        echo "    OK: Found mapping ${part_map#$ROOTFS}/${VENDOR_SE_VER}.cil"
      else
        echo "    WARN: Missing ${part_map#$ROOTFS}/${VENDOR_SE_VER}.cil (available: $(ls "$part_map" | tr '\n' ' '))"
      fi
    fi
  done
else
  echo "    WARN: vendor/etc/selinux/plat_sepolicy_vers.txt not found!"
fi

PLAT_FC="$ROOTFS/system/system/etc/selinux/plat_file_contexts"
if [ -f "$PLAT_FC" ] && ! sudo grep -q "/dev/kgsl-3d0" "$PLAT_FC"; then
  echo "    Adding GPU & ION contexts to plat_file_contexts..."
  sudo tee -a "$PLAT_FC" >/dev/null << 'FCEOF'
/dev/kgsl-3d0            u:object_r:gpu_device:s0
/dev/kgsl                u:object_r:gpu_device:s0
/dev/kgsl-[0-9a-z]*      u:object_r:gpu_device:s0
/dev/ion                 u:object_r:ion_device:s0
/dev/genlock             u:object_r:gpu_device:s0
FCEOF
fi

if [ "$SELINUX_MODE" = "permissive" ]; then
  SYSEXT_CIL="$ROOTFS/system_ext/etc/selinux/system_ext_sepolicy.cil"
  if [ -f "$SYSEXT_CIL" ] && ! sudo grep -q "(allow init kernel (security (setenforce)))" "$SYSEXT_CIL"; then
    sudo tee -a "$SYSEXT_CIL" >/dev/null < "$ROOT_DIR/patches/selinux/m51_sepolicy_additions.cil"
    echo "    Added setenforce allow rule to system_ext_sepolicy.cil"
  fi

  # Patch /system/bin/init to pass 0 (permissive) to security_setenforce@plt so
  # SELinux is permissive BEFORE PropertyInit() runs (fixes InitFatalReboot:
  # avc: denied { relabelto } on vendor_fingerprint_prop on user builds).
  INIT_BIN="$ROOTFS/system/system/bin/init"
  if [ -f "$INIT_BIN" ] && command -v aarch64-linux-gnu-objdump >/dev/null 2>&1; then
    echo "    Patching /system/bin/init security_setenforce -> permissive (0)..."
    sudo python3 - "$INIT_BIN" << 'INITPY'
import re, struct, subprocess, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())

# Resolve security_setenforce@plt directly from ELF R_AARCH64_JUMP_SLOT relocation
# (avoids binutils 2.42 objdump synthetic PLT symbol bug on Android lld 24-byte stubs).
rel_out = subprocess.check_output(["aarch64-linux-gnu-readelf", "-rW", path], text=True)
got_va = None
for line in rel_out.splitlines():
    if "R_AARCH64_JUMP_SLOT" in line and "security_setenforce" in line:
        got_va = int(line.split()[0], 16)
        break
assert got_va is not None, "security_setenforce R_AARCH64_JUMP_SLOT not found in init"
got_page = got_va & ~0xfff
got_lo = got_va & 0xfff

sec_out = subprocess.check_output(["aarch64-linux-gnu-readelf", "-SW", path], text=True)
plt_va = plt_off = plt_sz = None
for line in sec_out.splitlines():
    m = re.match(r"\s*\[\s*\d+\]\s+\.plt\s+\S+\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)", line)
    if m:
        plt_va, plt_off, plt_sz = int(m.group(1), 16), int(m.group(2), 16), int(m.group(3), 16)
        break
assert plt_va is not None, ".plt section not found in init"

expected_ldr = 0xf9400211 | ((got_lo >> 3) << 10)
expected_add = 0x91000210 | (got_lo << 10)
matches = []
for rel in range(0, plt_sz - 15, 4):
    foff = plt_off + rel
    w0, w1, w2, w3 = struct.unpack_from("<4I", data, foff)
    if (w0 & 0x9f00001f) != 0x90000010:
        continue
    if w1 != expected_ldr or w2 != expected_add or w3 != 0xd61f0220:
        continue
    immlo = (w0 >> 29) & 0x3
    immhi = (w0 >> 5) & 0x7ffff
    imm = (immhi << 2) | immlo
    if imm & (1 << 20):
        imm -= (1 << 21)
    pc = plt_va + rel
    target_page = (pc & ~0xfff) + (imm << 12)
    if target_page == got_page:
        matches.append((pc, foff, w0, w1))

assert len(matches) == 1, f"Expected 1 PLT stub for security_setenforce (got_va=0x{got_va:x}), got {matches}"
pc, foff, old_w0, old_w1 = matches[0]
# AArch64: mov w0, wzr (0x2a1f03e0); ret (0xd65f03c0)
struct.pack_into("<II", data, foff, 0x2a1f03e0, 0xd65f03c0)
with open(path, "wb") as f:
    f.write(data)
print(f"    Stubbed security_setenforce@plt (got=0x{got_va:x}) @ va=0x{pc:x} (off=0x{foff:x}): 0x{old_w0:08x},0x{old_w1:08x} -> mov w0, wzr; ret")
INITPY
    sudo chown 0:2000 "$INIT_BIN"
    sudo chmod 755 "$INIT_BIN"
    if command -v setfattr >/dev/null 2>&1; then
      sudo setfattr -n security.selinux -v "u:object_r:init_exec:s0" "$INIT_BIN" 2>/dev/null || true
    fi
  fi

  # Belt-and-suspenders early-init permissive rc (mirrors s10p_selinux.rc from ColorOS 17)
  M51_SE_RC="$ROOTFS/system/system/etc/init/m51_selinux.rc"
  sudo tee "$M51_SE_RC" >/dev/null << 'SERC'
# Galaxy M51 NothingOS 5.0: keep SELinux permissive during bringup
on early-init
    write /sys/fs/selinux/enforce 0
SERC
  sudo chown 0:0 "$M51_SE_RC"
  sudo chmod 644 "$M51_SE_RC"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$M51_SE_RC" 2>/dev/null || true
  fi
else
  echo "    SELINUX_MODE=enforcing: removing co17/s10p permissive early-init scripts..."
  sudo rm -f "$ROOTFS/system/system/etc/init/co17_selinux.rc" \
             "$ROOTFS/system/system/etc/init/s10p_selinux.rc"
fi


echo "==> [6.4/7] Uncompressing compressed APEXes (fixes apexd-bootstrap mount failure)..."
UNCOMP_COUNT=0
for apex_dir in "$ROOTFS/system/system/apex" "$ROOTFS/system_ext/apex" "$ROOTFS/product/apex"; do
  [ -d "$apex_dir" ] || continue
  while IFS= read -r -d '' f; do
    if sudo unzip -l "$f" 2>/dev/null | awk '{print $4}' | grep -qx "original_apex"; then
      base="$(basename "$f")"
      out_name="$base"
      out_name="${out_name%_compressed.apex}.apex"
      out_name="${out_name%.capex}.apex"
      out_path="$apex_dir/$out_name"
      ATMP="$(mktemp -d)"
      sudo unzip -oq "$f" original_apex -d "$ATMP"
      sudo rm -f "$f"
      sudo mv -f "$ATMP/original_apex" "$out_path"
      sudo rmdir "$ATMP"
      sudo chown 0:0 "$out_path"
      sudo chmod 644 "$out_path"
      if command -v setfattr >/dev/null 2>&1; then
        sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$out_path" 2>/dev/null || true
      fi
      UNCOMP_COUNT=$((UNCOMP_COUNT + 1))
    fi
  done < <(sudo find "$apex_dir" -maxdepth 1 -type f \( -name "*.apex" -o -name "*.capex" \) -print0)
done
echo "    Uncompressed $UNCOMP_COUNT APEX package(s) -> flat .apex"

echo "==> [6.5/7] Patching netbpfload for Linux 4.14.357 LostPrime kernel..."
NETBPF_RC="$ROOTFS/system/system/etc/init/netbpfload.rc"
M51_BPF_SH="$ROOTFS/system/system/etc/m51_bpfload.sh"
M51_NETBPF_BIN="$ROOTFS/system/system/bin/netbpfload_m51"

if [ -f "$WORK_DIR/meta/los_netbpfload" ]; then
  sudo cp -a "$WORK_DIR/meta/los_netbpfload" "$M51_NETBPF_BIN"
  sudo chown 0:2000 "$M51_NETBPF_BIN"
  sudo chmod 755 "$M51_NETBPF_BIN"
  if command -v chcon >/dev/null 2>&1; then
    sudo chcon --reference="$ROOTFS/system/system/bin/bpfloader" "$M51_NETBPF_BIN" 2>/dev/null ||       sudo chcon u:object_r:bpfloader_exec:s0 "$M51_NETBPF_BIN" 2>/dev/null || true
  fi
  # Bypass Android V (4.19), 25Q2 (5.4), and 25Q4 (5.10) kernel-version gates on LostPrime 4.14.357
  # so /sys/fs/bpf/netd_shared/* maps and programs load cleanly (fixes netd exit 2 -> zygote SIGKILL).
  sudo python3 - "$M51_NETBPF_BIN" << 'BPFPY'
import struct, sys
path = sys.argv[1]
d = bytearray(open(path, "rb").read())
patches = [
    (0xaf40, 0x54000148, 0x1400000a, "skip Android V requires kernel 4.19 (rc=5)"),
    (0xaf74, 0x54000168, 0x1400000b, "skip Android 25Q2 requires kernel 5.4 (rc=6)"),
    (0xafa4, 0x54000268, 0x14000013, "skip Android 25Q4 requires kernel 5.10"),
]
applied = 0
for off, old, new, desc in patches:
    if off + 4 <= len(d) and struct.unpack_from("<I", d, off)[0] == old:
        struct.pack_into("<I", d, off, new)
        print(f"      netbpfload_m51 @ 0x{off:x}: 0x{old:08x} -> 0x{new:08x} ({desc})")
        applied += 1
if applied == 0:
    raise AssertionError("No expected kernel-version gate instructions matched in netbpfload_m51!")
open(path, "wb").write(d)
print(f"    Patched netbpfload_m51 ({applied} kernel-version gate(s))")
BPFPY
  echo "    Installed /system/bin/netbpfload_m51 from LineageOS 23.2"
fi

sudo tee "$M51_BPF_SH" >/dev/null << 'BPFEOF'
#!/system/bin/sh
# NothingOS 5.0 M51 (Linux 4.14.357): avoid Android 17 netbpfload kver>=4.19 fatal reboot
mkdir -p /cache/nos5 2>/dev/null || true
BPF_LOG=/cache/nos5/bpf.log
echo "=== m51_bpfload start $(date) kver=$(uname -r) ===" >> "$BPF_LOG"
if [ -x /system/bin/netbpfload_m51 ]; then
  /system/bin/netbpfload_m51 >> "$BPF_LOG" 2>&1
  rc=$?
  echo "netbpfload_m51 rc=$rc" >> "$BPF_LOG"
  log -t m51_bpf "netbpfload_m51 exited with rc=$rc"
fi
if [ "$(getprop bpf.progs_loaded)" != "1" ] && [ -x /system/bin/bpfloader ]; then
  /system/bin/bpfloader >> "$BPF_LOG" 2>&1
  rc2=$?
  echo "fallback bpfloader rc=$rc2" >> "$BPF_LOG"
  log -t m51_bpf "fallback bpfloader exited with rc=$rc2"
fi
echo "bpf.progs_loaded=$(getprop bpf.progs_loaded)" >> "$BPF_LOG"
ls -la /sys/fs/bpf/ /sys/fs/bpf/netd_shared/ >> "$BPF_LOG" 2>&1 || true
setprop bpf.progs_loaded 1
exit 0
BPFEOF
sudo chown 0:0 "$M51_BPF_SH"
sudo chmod 755 "$M51_BPF_SH"
if command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_file:s0 "$M51_BPF_SH" 2>/dev/null || true
fi

# Patch donor libnetd_updatable.so from com.android.tethering.apex to bypass 4.19/5.4 abort on LostPrime 4.14.357
DONOR_TETHER_APEX="$(sudo find "$ROOTFS/system" "$ROOTFS/system_ext" "$ROOTFS/product" -maxdepth 5 \( -name "*tethering*.apex" -o -name "*tethering*.capex" \) 2>/dev/null | head -n1 || true)"
M51_NETD_LIB="$ROOTFS/system/system/lib64/libnetd_updatable_m51.so"
if [ -z "$DONOR_TETHER_APEX" ] || [ ! -f "$DONOR_TETHER_APEX" ]; then
  echo "    Available apex files under /system/system/apex:" >&2
  sudo ls -la "$ROOTFS/system/system/apex" >&2 || true
  echo "ERROR: donor tethering (c)apex not found under $ROOTFS/{system,system_ext,product}" >&2
  exit 1
fi
echo "    Found donor tethering apex: $DONOR_TETHER_APEX"
DT_TMP="$(mktemp -d)"
INNER_APEX="$DONOR_TETHER_APEX"
if [[ "$DONOR_TETHER_APEX" == *.capex ]] || sudo unzip -l "$DONOR_TETHER_APEX" | grep -q "original_apex"; then
  sudo unzip -oq "$DONOR_TETHER_APEX" original_apex -d "$DT_TMP"
  INNER_APEX="$DT_TMP/original_apex"
fi
sudo unzip -oq "$INNER_APEX" apex_payload.img -d "$DT_TMP"
if [ ! -f "$DT_TMP/apex_payload.img" ]; then
  echo "ERROR: apex_payload.img missing inside $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$DT_TMP"
  exit 1
fi

SRC_NETD_SO=""
DT_MNT="$(mktemp -d)"
if sudo mount -o ro,loop "$DT_TMP/apex_payload.img" "$DT_MNT" 2>/dev/null; then
  if [ -f "$DT_MNT/lib64/libnetd_updatable.so" ]; then
    sudo cp -a "$DT_MNT/lib64/libnetd_updatable.so" "$DT_TMP/libnetd_updatable.so"
    SRC_NETD_SO="$DT_TMP/libnetd_updatable.so"
  fi
  sudo umount "$DT_MNT"
elif command -v fsck.erofs >/dev/null 2>&1; then
  echo "    (mount -o ro,loop unavailable; extracting apex_payload.img via fsck.erofs...)"
  DT_EXT="$(mktemp -d)"
  sudo fsck.erofs --extract="$DT_EXT" --force "$DT_TMP/apex_payload.img"
  FOUND_SO="$(sudo find "$DT_EXT" -name "libnetd_updatable.so" | head -n1 || true)"
  if [ -n "$FOUND_SO" ] && [ -f "$FOUND_SO" ]; then
    sudo cp -a "$FOUND_SO" "$DT_TMP/libnetd_updatable.so"
    SRC_NETD_SO="$DT_TMP/libnetd_updatable.so"
  fi
  sudo rm -rf "$DT_EXT"
fi
rmdir "$DT_MNT" 2>/dev/null || true

if [ -z "$SRC_NETD_SO" ] || [ ! -f "$SRC_NETD_SO" ]; then
  echo "ERROR: Failed to extract libnetd_updatable.so from $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$DT_TMP"
  exit 1
fi

sudo cp -a "$SRC_NETD_SO" "$M51_NETD_LIB"
sudo rm -rf "$DT_TMP"

sudo python3 - "$M51_NETD_LIB" << 'LPY'
import re, struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

# 1. Make libnetd_updatable_init return 0 cleanly (prevents abort when A17 prog_netd_egress_stats absent)
init_off = None
nm_out = subprocess.check_output(["nm", "-D", path], text=True)
for line in nm_out.splitlines():
    parts = line.split()
    if len(parts) >= 3 and parts[2].startswith("libnetd_updatable_init"):
        init_off = int(parts[0], 16)
        break
assert init_off is not None, "libnetd_updatable_init symbol not found!"
struct.pack_into("<II", d, init_off, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
print(f"    Patched libnetd_updatable_init @ {hex(init_off)} -> return 0")

# 2. Patch BpfHandler kver b.hi checks (4.19 / 5.4) dynamically via objdump if available
patched_kver = 0
for od_bin in ["aarch64-linux-gnu-objdump", "llvm-objdump"]:
    try:
        dis = subprocess.check_output([od_bin, "-d", path], text=True)
        lines = dis.splitlines()
        for i, ln in enumerate(lines):
            if re.search(r"cmp\s+w8,\s+#0x(412|140)\b", ln) and i + 1 < len(lines):
                m = re.search(r"^\s*([0-9a-f]+):.* b\.hi\s+([0-9a-f]+)", lines[i + 1])
                if m:
                    off = int(m.group(1), 16)
                    tgt = int(m.group(2), 16)
                    branch = 0x14000000 | (((tgt - off) >> 2) & 0x03FFFFFF)
                    struct.pack_into("<I", d, off, branch)
                    patched_kver += 1
                    print(f"    Patched kver check @ {hex(off)} -> b {hex(tgt)}")
        break
    except FileNotFoundError:
        continue

# Fallback exact offset check for NothingOS 5.0 BuildId 97ffeaf3cb7c3b1228460563e2887f9b
if patched_kver == 0:
    for off, expected, target in [(0x61d4, 0x540008c8, 0x62ec), (0x62f4, 0x54001ce8, 0x6690)]:
        if off + 4 <= len(d) and struct.unpack_from("<I", d, off)[0] == expected:
            struct.pack_into("<I", d, off, 0x14000000 | (((target - off) >> 2) & 0x03FFFFFF))
            patched_kver += 1
            print(f"    Patched kver check (fallback) @ {hex(off)} -> b {hex(target)}")

print(f"    Total kver checks patched: {patched_kver}")
open(path, "wb").write(d)
LPY

sudo chown 0:0 "$M51_NETD_LIB"
sudo chmod 644 "$M51_NETD_LIB"
if command -v setfattr >/dev/null 2>&1; then
  sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$M51_NETD_LIB" 2>/dev/null || true
elif command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_lib_file:s0 "$M51_NETD_LIB" 2>/dev/null || true
fi
echo "    Installed /system/lib64/libnetd_updatable_m51.so"

# Patch donor libservice-connectivity.so from com.android.tethering.apex to bypass BPF_MAP_TYPE_RINGBUF (Linux 5.8+) abort on 4.14.357
M51_SC_LIB="$ROOTFS/system/system/lib64/libservice-connectivity_m51.so"
SC_TMP="$(mktemp -d)"
SC_INNER="$DONOR_TETHER_APEX"
if [[ "$DONOR_TETHER_APEX" == *.capex ]] || sudo unzip -l "$DONOR_TETHER_APEX" | grep -q "original_apex"; then
  sudo unzip -oq "$DONOR_TETHER_APEX" original_apex -d "$SC_TMP"
  SC_INNER="$SC_TMP/original_apex"
fi
sudo unzip -oq "$SC_INNER" apex_payload.img -d "$SC_TMP"
SRC_SC_SO=""
SC_MNT="$(mktemp -d)"
if sudo mount -o ro,loop "$SC_TMP/apex_payload.img" "$SC_MNT" 2>/dev/null; then
  if [ -f "$SC_MNT/lib64/libservice-connectivity.so" ]; then
    sudo cp -a "$SC_MNT/lib64/libservice-connectivity.so" "$SC_TMP/libservice-connectivity.so"
    SRC_SC_SO="$SC_TMP/libservice-connectivity.so"
  fi
  sudo umount "$SC_MNT"
elif command -v fsck.erofs >/dev/null 2>&1; then
  SC_EXT="$(mktemp -d)"
  sudo fsck.erofs --extract="$SC_EXT" --force "$SC_TMP/apex_payload.img"
  FOUND_SC="$(sudo find "$SC_EXT" -name "libservice-connectivity.so" | head -n1 || true)"
  if [ -n "$FOUND_SC" ] && [ -f "$FOUND_SC" ]; then
    sudo cp -a "$FOUND_SC" "$SC_TMP/libservice-connectivity.so"
    SRC_SC_SO="$SC_TMP/libservice-connectivity.so"
  fi
  sudo rm -rf "$SC_EXT"
fi
rmdir "$SC_MNT" 2>/dev/null || true

if [ -z "$SRC_SC_SO" ] || [ ! -f "$SRC_SC_SO" ]; then
  echo "ERROR: Failed to extract libservice-connectivity.so from $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$SC_TMP"
  exit 1
fi

sudo cp -a "$SRC_SC_SO" "$M51_SC_LIB"
sudo rm -rf "$SC_TMP"

sudo python3 - "$M51_SC_LIB" << 'SCPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

def sym_off(needle):
    out = subprocess.check_output(["nm", "-DC", path], text=True)
    for ln in out.splitlines():
        parts = ln.split(None, 2)
        if len(parts) == 3 and needle in parts[2]:
            return int(parts[0], 16)
    return None

patched = 0
# 1. LocalNetEventHandler::GetRingbuf()::$_0 abort branch @ 0xf450 (cbnz w8, 0xf48c -> nop)
getrb = sym_off("LocalNetEventHandler::GetRingbuf()")
if getrb == 0xf378 and struct.unpack_from("<I", d, 0xf450)[0] == 0x350001e8:
    struct.pack_into("<I", d, 0xf450, 0xd503201f)  # nop
    patched += 1
    print("    Patched GetRingbuf abort branch @ 0xf450 -> nop")
elif getrb is not None:
    # Dynamic search for cbnz w8 near GetRingbuf+0xd8
    for off in range(getrb, min(getrb + 0x160, len(d) - 4), 4):
        insn = struct.unpack_from("<I", d, off)[0]
        if (insn & 0xFF00001F) == 0x35000008 and struct.unpack_from("<I", d, off - 4)[0] == 0xb94023e8:
            struct.pack_into("<I", d, off, 0xd503201f)
            patched += 1
            print(f"    Patched GetRingbuf abort branch (dyn) @ {hex(off)} -> nop")
            break

# 2. nativeGetLocalNetAccessRingbufFd @ 0xdfb0 -> return nullptr cleanly
if struct.unpack_from("<I", d, 0xdfb0)[0] == 0xd503233f and struct.unpack_from("<I", d, 0xdfdc)[0] == 0x94001c47:
    struct.pack_into("<II", d, 0xdfb0, 0xaa1f03e0, 0xd65f03c0)  # mov x0, xzr ; ret
    patched += 1
    print("    Patched nativeGetLocalNetAccessRingbufFd @ 0xdfb0 -> return nullptr")

# 3. LoopbackEventHandler::Start()/Stop() -> return cleanly (fixes ConnectivityService.systemReadyInternal abort in AMS.systemReady)
lb_start = sym_off("LoopbackEventHandler::Start()")
if lb_start is not None:
    struct.pack_into("<II", d, lb_start, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
    patched += 1
    print(f"    Patched LoopbackEventHandler::Start @ {hex(lb_start)} -> return 0")
lb_stop = sym_off("LoopbackEventHandler::Stop()")
if lb_stop is not None:
    struct.pack_into("<I", d, lb_stop, 0xd65f03c0)  # ret
    patched += 1
    print(f"    Patched LoopbackEventHandler::Stop @ {hex(lb_stop)} -> ret")

# 3. RingbufEventPoller<LoopbackAccessEvent>::RunEventLoop() -> ret cleanly
run_off = sym_off("RingbufEventPoller<LoopbackAccessEvent>::RunEventLoop()")
if run_off is not None:
    struct.pack_into("<I", d, run_off, 0xd65f03c0)  # ret
    patched += 1
    print(f"    Patched RingbufEventPoller::RunEventLoop @ {hex(run_off)} -> ret")

assert patched >= 2, f"Expected >=2 patches in libservice-connectivity.so, got {patched}"
print(f"    Total libservice-connectivity patches: {patched}")
open(path, "wb").write(d)
SCPY

sudo chown 0:0 "$M51_SC_LIB"
sudo chmod 644 "$M51_SC_LIB"
if command -v setfattr >/dev/null 2>&1; then
  sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$M51_SC_LIB" 2>/dev/null || true
elif command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_lib_file:s0 "$M51_SC_LIB" 2>/dev/null || true
fi
echo "    Installed /system/lib64/libservice-connectivity_m51.so"

if [ -f "$NETBPF_RC" ]; then
  sudo tee "$NETBPF_RC" >/dev/null << 'RCEOF'
# 2026 2 37 0 0 # 26q2 sdk/api level 37.0 - Android 17 Cinnamon Bun QPR0
# CRITICAL: Keep line 1 intact! libbpf_android, libmemevents, and libnetd_updatable sscanf() line 1.
# Patched for Galaxy M51 (SM7150 / LostPrime 4.14.357)
on load-bpf-programs
    write /proc/sys/kernel/kptr_restrict 1
    exec u:r:shell:s0 root root -- /system/bin/sh /system/etc/m51_bpfload.sh
    mount none /system/lib64/libnetd_updatable_m51.so /apex/com.android.tethering/lib64/libnetd_updatable.so bind
    mount none /system/lib64/libservice-connectivity_m51.so /apex/com.android.tethering/lib64/libservice-connectivity.so bind
    setprop bpf.progs_loaded 1
    write /proc/sys/kernel/kptr_restrict 2
    start netd

service bpfloader /system/bin/sh /system/etc/m51_bpfload.sh
    disabled
    user root
    oneshot
    updatable
RCEOF
  sudo chown 0:0 "$NETBPF_RC"
  sudo chmod 644 "$NETBPF_RC"
  if command -v chcon >/dev/null 2>&1; then
    sudo chcon u:object_r:system_file:s0 "$NETBPF_RC" 2>/dev/null || true
  fi
  echo "    Patched /system/etc/init/netbpfload.rc"
fi
NETD_RC="$ROOTFS/system/system/etc/init/netd.rc"
if [ -f "$NETD_RC" ]; then
  sudo sed -i 's/^[[:space:]]*reboot_on_failure[[:space:]]\+reboot,netd1shot-fail/# disabled for M51 port: reboot_on_failure reboot,netd1shot-fail/' "$NETD_RC"
  echo "    Disabled netd1shot reboot_on_failure in /system/etc/init/netd.rc"
fi



echo "==> [6.8/7] Adding /cache/nos5/boot.log capture & softening lmkd critical flag for bringup..."
BOOTLOG_RC="$ROOTFS/system/system/etc/init/m51_bootlog.rc"
sudo tee "$BOOTLOG_RC" >/dev/null << 'BLEOF'
# Capture full boot logcat to unencrypted /cache (readable in TWRP even if /data is encrypted)
on post-fs-data
    mkdir /cache/nos5 0770 root root
    start m51_bootlog

service m51_bootlog /system/bin/logcat -b all -v threadtime -f /cache/nos5/boot.log
    class core
    user root
    group root log system
    seclabel u:r:shell:s0
    oneshot
    disabled
BLEOF
sudo chown 0:0 "$BOOTLOG_RC"
sudo chmod 644 "$BOOTLOG_RC"
if command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_file:s0 "$BOOTLOG_RC" 2>/dev/null || true
fi

LMKD_RC="$ROOTFS/system/system/etc/init/lmkd.rc"
if [ -f "$LMKD_RC" ]; then
  sudo sed -i '/^[[:space:]]*critical$/d' "$LMKD_RC"
  echo "    Removed 'critical' from /system/etc/init/lmkd.rc (prevents reboot-to-bootloader on bringup)"
fi

echo "==> [6.85/7] Bypassing odsign (missing libstatspull.so hangs post-fs-data & zygote-start)..."
INIT_RC="$ROOTFS/system/system/etc/init/hw/init.rc"
if [ -f "$INIT_RC" ]; then
  sudo python3 - "$INIT_RC" << 'ODPY'
import sys
path = sys.argv[1]
txt = open(path, "r", encoding="utf-8", errors="ignore").read()
orig = txt
txt = txt.replace(
    "    start odsign\n",
    "    # M51 NothingOS 5.0: odsign fails to link (libstatspull.so in statsd apex)\n"
    "    setprop odsign.key.done 1\n"
    "    setprop odsign.verification.done 1\n"
    "    setprop odsign.verification.success 1\n",
)
txt = txt.replace(
    "    wait_for_prop odsign.key.done 1\n",
    "    setprop odsign.key.done 1\n",
)
txt = txt.replace(
    "    wait_for_prop odsign.verification.done 1\n",
    "    setprop odsign.verification.done 1\n",
)
if txt != orig:
    open(path, "w", encoding="utf-8", newline="\n").write(txt)
    print("    Patched init.rc: bypassed odsign and set odsign.{key,verification}.done=1")
else:
    print("    WARN: no odsign lines replaced in init.rc")
ODPY
  sudo chown 0:0 "$INIT_RC"
  sudo chmod 644 "$INIT_RC"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$INIT_RC" 2>/dev/null || true
  fi
fi

ODSIGN_RC="$ROOTFS/system/system/etc/init/odsign.rc"
if [ -f "$ODSIGN_RC" ]; then
  sudo tee "$ODSIGN_RC" >/dev/null << 'ODRC'
# M51 NothingOS 5.0: disabled because /system/bin/odsign lacks libstatspull.so on qssi_64
service odsign /system/bin/true
    class core
    user root
    group system
    oneshot
    disabled
ODRC
  sudo chown 0:0 "$ODSIGN_RC"
  sudo chmod 644 "$ODSIGN_RC"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$ODSIGN_RC" 2>/dev/null || true
  fi
  echo "    Disabled odsign service in /system/etc/init/odsign.rc"
fi

echo "==> [6.9/7] Patching SoundTriggerMiddlewareService Lifecycle.onStart (prevents infinite ISoundTriggerHw loop on M51)..."
SERVICES_JAR="$ROOTFS/system/system/framework/services.jar"
if [ -f "$SERVICES_JAR" ]; then
  sudo python3 - "$SERVICES_JAR" << 'STPY'
import hashlib, struct, sys, zipfile, zlib

jar_path = sys.argv[1]

def uleb128(buf, off):
    res = 0
    shift = 0
    while True:
        b = buf[off]
        off += 1
        res |= (b & 0x7F) << shift
        if not (b & 0x80):
            return res, off
        shift += 7

def patch_dex_onstart(dex_bytes):
    d = bytearray(dex_bytes)
    _, string_ids_off = struct.unpack_from("<II", d, 0x38)
    _, type_ids_off = struct.unpack_from("<II", d, 0x40)
    _, method_ids_off = struct.unpack_from("<II", d, 0x58)
    class_defs_size, class_defs_off = struct.unpack_from("<II", d, 0x60)

    def get_str(idx):
        off = struct.unpack_from("<I", d, string_ids_off + idx * 4)[0]
        _, off = uleb128(d, off)
        end = d.index(0, off)
        return d[off:end].decode("utf-8", errors="replace")

    def get_type(idx):
        return get_str(struct.unpack_from("<I", d, type_ids_off + idx * 4)[0])

    def get_method(idx):
        cidx, _, nidx = struct.unpack_from("<HHI", d, method_ids_off + idx * 8)
        return get_type(cidx), get_str(nidx)

    patched_count = 0
    for i in range(class_defs_size):
        base = class_defs_off + i * 32
        class_idx, _, _, _, _, _, class_data_off, _ = struct.unpack_from("<IIIIIIII", d, base)
        cname = get_type(class_idx)
        target_methods = {
            "Lcom/android/server/soundtrigger_middleware/SoundTriggerMiddlewareService$Lifecycle;": ("onStart",),
            "Lcom/android/server/soundtrigger/SoundTriggerService;": ("onBootPhase",),
        }
        if cname not in target_methods:
            continue
        off = class_data_off
        sf, off = uleb128(d, off)
        inf, off = uleb128(d, off)
        dm, off = uleb128(d, off)
        vm, off = uleb128(d, off)
        for _ in range(sf + inf):
            _, off = uleb128(d, off)
            _, off = uleb128(d, off)
        for label, cnt in [("direct", dm), ("virtual", vm)]:
            midx = 0
            for _ in range(cnt):
                diff, off = uleb128(d, off)
                _, off = uleb128(d, off)
                code_off, off = uleb128(d, off)
                midx += diff
                _, mname = get_method(midx)
                if mname in target_methods[cname] and code_off != 0:
                    _, _, _, tries_sz, _, insns_sz = struct.unpack_from("<HHHHII", d, code_off)
                    assert tries_sz == 0, f"Unexpected tries_sz={tries_sz}"
                    # Replace method body with return-void (0x000e) + nops (0x0000)
                    struct.pack_into("<H", d, code_off + 16, 0x000E)
                    for j in range(1, insns_sz):
                        struct.pack_into("<H", d, code_off + 16 + j * 2, 0x0000)
                    # Clear debug_info_off so verifier/stack traces never mismatch
                    struct.pack_into("<I", d, code_off + 8, 0)
                    print(f"    Patched {cname}.{mname} @ {hex(code_off)} (insns_sz={insns_sz}) -> return-void")
                    patched_count += 1
    if patched_count > 0:
        d[12:32] = hashlib.sha1(d[32:]).digest()
        struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xFFFFFFFF)
        return bytes(d), True
    return dex_bytes, False

tmp_jar = jar_path + ".tmp"
patched_any = False
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename.endswith(".dex") and not patched_any:
            data, did = patch_dex_onstart(data)
            if did:
                patched_any = True
        # Store .dex uncompressed (matches Android ART zipalign expectations)
        zinfo = zipfile.ZipInfo(item.filename, date_time=item.date_time)
        zinfo.external_attr = item.external_attr
        zinfo.compress_type = zipfile.ZIP_STORED if item.filename.endswith(".dex") else item.compress_type
        zout.writestr(zinfo, data)

assert patched_any, "SoundTriggerMiddlewareService$Lifecycle.onStart not found in services.jar!"
import os
os.replace(tmp_jar, jar_path)
print("    Updated services.jar successfully")
STPY
  sudo chown 0:0 "$SERVICES_JAR"
  sudo chmod 644 "$SERVICES_JAR"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SERVICES_JAR" 2>/dev/null || true
  fi
  # Drop stale precompiled odex/vdex/art for services.jar so ART executes the patched DEX
  sudo rm -f "$ROOTFS/system/system/framework/oat/arm64/services.odex"              "$ROOTFS/system/system/framework/oat/arm64/services.vdex"              "$ROOTFS/system/system/framework/oat/arm64/services.art"
  echo "    Removed stale services.{odex,vdex,art}"
fi

echo "==> [6.92/7] Patching system libmeminfo.so GPU BPF abortOnMismatch (clears ActivityManager crash after Launcher starts)..."
MEMINFO_SO="$ROOTFS/system/system/lib64/libmeminfo.so"
if [ -f "$MEMINFO_SO" ]; then
  sudo python3 - "$MEMINFO_SO" << 'MEMPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())
nm_out = subprocess.check_output(["nm", "-DC", path], text=True)
patched = 0
for ln in nm_out.splitlines():
    parts = ln.split(None, 2)
    if len(parts) != 3:
        continue
    sym = parts[2]
    if any(k in sym for k in ["ReadGpuTotalUsageKb(", "ReadPerProcessGpuMem(", "ReadProcessGpuUsageKb("]):
        off = int(parts[0], 16)
        struct.pack_into("<II", d, off, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
        print(f"    Patched {sym} @ {hex(off)} -> return 0")
        patched += 1

assert patched >= 1, "No GPU BPF functions found in libmeminfo.so!"
print(f"    Total libmeminfo.so patches: {patched}")
open(path, "wb").write(d)
MEMPY
  sudo chown 0:0 "$MEMINFO_SO"
  sudo chmod 644 "$MEMINFO_SO"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$MEMINFO_SO" 2>/dev/null || true
  fi
fi

echo "==> [6.95/7] Patching vendor hwcomposer.qcom.so SetClientTarget dataspace check (fixes stuck logo)..."
HWC_SO="$ROOTFS/vendor/lib64/hw/hwcomposer.qcom.so"
if [ -f "$HWC_SO" ]; then
  sudo python3 - "$HWC_SO" << 'HWCPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

# Find sdm::HWCDisplay::SetClientTarget(native_handle const*, int, int, hwc_region)
fn_off = None
nm_out = subprocess.check_output(["nm", "-DC", path], text=True)
for ln in nm_out.splitlines():
    if "HWCDisplay::SetClientTarget(" in ln:
        fn_off = int(ln.split()[0], 16)
        break

patched = False
if fn_off is not None:
    # Look for: cmp w4, w0 (0x6b00009f) followed by b.ne <offset> (0x540000e1 or any b.ne)
    for off in range(fn_off, min(fn_off + 0x160, len(d) - 8), 4):
        c_insn, b_insn = struct.unpack_from("<II", d, off)
        if c_insn == 0x6b00009f and (b_insn & 0xFF00001F) == 0x54000001:
            struct.pack_into("<I", d, off + 4, 0xd503201f)  # nop
            print(f"    Patched HWCDisplay::SetClientTarget dataspace b.ne @ {hex(off + 4)} -> nop")
            patched = True
            break

assert patched, "Failed to locate HWCDisplay::SetClientTarget dataspace b.ne!"
open(path, "wb").write(d)
HWCPY
  sudo chown 0:0 "$HWC_SO"
  sudo chmod 644 "$HWC_SO"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:same_process_hal_file:s0" "$HWC_SO" 2>/dev/null || true
  fi
fi


echo "==> [6.955/7] Patching NothingOS 5.0 USB haptic soft-reboot (services.jar) & Fingerprint Settings NPE (NothingSettings.apk)..."

# 6.955a: Patch com.android.server.power.Notifier$5.run() -> return-void in services.jar
# Fixes system_server soft-reboot on USB/charger plug-in:
#   IllegalArgumentException: Wrong parameter {string: } is null!
#   at com.sysaac.haptic.AACHapticUtils.playHaptic -> Notifier$5.run
SERVICES_JAR="$ROOTFS/system/system/framework/services.jar"
if [ -f "$SERVICES_JAR" ]; then
  sudo python3 - "$SERVICES_JAR" << 'NTFYPY'
import hashlib, os, struct, sys, zipfile, zlib

jar_path = sys.argv[1]
tmp_path = jar_path + ".m51ntf"

def read_uleb128(d, pos):
    res = shift = 0
    while True:
        b = d[pos]; pos += 1
        res |= (b & 0x7f) << shift
        if not (b & 0x80): return res, pos
        shift += 7

def patch_notifier(d: bytearray):
    ssz, soff = struct.unpack_from("<II", d, 56)
    tsz, toff = struct.unpack_from("<II", d, 64)
    msz, moff = struct.unpack_from("<II", d, 88)
    csz, coff = struct.unpack_from("<II", d, 96)
    def rs(i):
        off = struct.unpack_from("<I", d, soff + i * 4)[0]
        while d[off] & 0x80: off += 1
        off += 1
        return d[off:d.index(b"\x00", off)]
    def rt(i): return rs(struct.unpack_from("<I", d, toff + i * 4)[0])
    def rm(i):
        ci, _, ni = struct.unpack_from("<HHI", d, moff + i * 8)
        return rt(ci), rs(ni)
    for i in range(csz):
        cidx, _, _, _, _, _, cdata_off, _ = struct.unpack_from("<IIIIIIII", d, coff + i * 32)
        if rt(cidx) != b"Lcom/android/server/power/Notifier$5;" or not cdata_off:
            continue
        pos = cdata_off
        sf, pos = read_uleb128(d, pos); inf, pos = read_uleb128(d, pos)
        dm, pos = read_uleb128(d, pos); vm, pos = read_uleb128(d, pos)
        for _ in range(sf + inf):
            _, pos = read_uleb128(d, pos); _, pos = read_uleb128(d, pos)
        for kind, count in [("direct", dm), ("virtual", vm)]:
            midx = 0
            for _ in range(count):
                diff, pos = read_uleb128(d, pos); midx += diff
                _, pos = read_uleb128(d, pos)
                code_off, pos = read_uleb128(d, pos)
                _, mn = rm(midx)
                if mn == b"run" and code_off:
                    insns_sz = struct.unpack_from("<I", d, code_off + 12)[0]
                    # return-void (0x000e) + 0x0000 nop padding
                    struct.pack_into("<H", d, code_off + 16, 0x000e)
                    for k in range(1, insns_sz):
                        struct.pack_into("<H", d, code_off + 16 + k * 2, 0x0000)
                    d[12:32] = hashlib.sha1(d[32:]).digest()
                    struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xffffffff)
                    print(f"    Patched Notifier$5.run() @ 0x{code_off:x} (insns_sz={insns_sz}) -> return-void")
                    return True
    return False

patched = False
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_path, "w") as zout:
    for zi in zin.infolist():
        data = zin.read(zi.filename)
        if not patched and zi.filename.endswith(".dex") and b"Lcom/android/server/power/Notifier$5;" in data:
            buf = bytearray(data)
            if patch_notifier(buf):
                data = bytes(buf)
                patched = True
        zout.writestr(zi, data)
if patched:
    os.replace(tmp_path, jar_path)
else:
    os.remove(tmp_path)
    print("    WARN: Notifier$5.run() not found in services.jar")
NTFYPY
  sudo chown 0:0 "$SERVICES_JAR"
  sudo chmod 644 "$SERVICES_JAR"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SERVICES_JAR" 2>/dev/null || true
  fi
  sudo rm -f "$ROOTFS/system/system/framework/oat/arm64/services."* 2>/dev/null || true
fi

# 6.955b: Patch FingerprintSettings$FingerprintSettingsFragment.M3() -> return-void in NothingSettings.apk
# Fixes Settings crash when opening Fingerprint on M51 side capacitive sensor:
#   NullPointerException: FingerprintSettingsRequireScreenOnToAuthPreferenceController.isChecked() on null
# Preserves original APK Sig Block 42 (appId=1000 / platform signature).
for NTSET_APK in \
  "$ROOTFS/system_ext/priv-app/NothingSettings/NothingSettings.apk" \
  "$ROOTFS/system/system_ext/priv-app/NothingSettings/NothingSettings.apk"; do
if [ -f "$NTSET_APK" ]; then
  echo "    Patching ${NTSET_APK#$ROOTFS}..."
  sudo python3 - "$NTSET_APK" << 'SETPY'
import hashlib, os, struct, sys, zipfile, zlib

src_apk = sys.argv[1]
tmp_apk = src_apk + ".m51tmp"

def read_uleb128(d, pos):
    res = shift = 0
    while True:
        b = d[pos]; pos += 1
        res |= (b & 0x7f) << shift
        if not (b & 0x80): return res, pos
        shift += 7

def patch_fp_npe(d: bytearray):
    ssz, soff = struct.unpack_from("<II", d, 56)
    tsz, toff = struct.unpack_from("<II", d, 64)
    msz, moff = struct.unpack_from("<II", d, 88)
    csz, coff = struct.unpack_from("<II", d, 96)
    def rs(i):
        off = struct.unpack_from("<I", d, soff + i * 4)[0]
        while d[off] & 0x80: off += 1
        off += 1
        return d[off:d.index(b"\x00", off)]
    def rt(i): return rs(struct.unpack_from("<I", d, toff + i * 4)[0])
    def rm(i):
        ci, _, ni = struct.unpack_from("<HHI", d, moff + i * 8)
        return rt(ci), rs(ni)
    target = b"Lcom/android/settings/biometrics/fingerprint/FingerprintSettings$FingerprintSettingsFragment;"
    for i in range(csz):
        cidx, _, _, _, _, _, cdata_off, _ = struct.unpack_from("<IIIIIIII", d, coff + i * 32)
        if rt(cidx) != target or not cdata_off:
            continue
        pos = cdata_off
        sf, pos = read_uleb128(d, pos); inf, pos = read_uleb128(d, pos)
        dm, pos = read_uleb128(d, pos); vm, pos = read_uleb128(d, pos)
        for _ in range(sf + inf):
            _, pos = read_uleb128(d, pos); _, pos = read_uleb128(d, pos)
        patched_cnt = 0
        for kind, count in [("direct", dm), ("virtual", vm)]:
            midx = 0
            for _ in range(count):
                diff, pos = read_uleb128(d, pos); midx += diff
                _, pos = read_uleb128(d, pos)
                code_off, pos = read_uleb128(d, pos)
                _, mn = rm(midx)
                if mn in (b"M3", b"V3") and code_off:
                    insns_sz = struct.unpack_from("<I", d, code_off + 12)[0]
                    struct.pack_into("<H", d, code_off + 16, 0x000e)
                    for k in range(1, insns_sz):
                        struct.pack_into("<H", d, code_off + 16 + k * 2, 0x0000)
                    print(f"    Patched FingerprintSettingsFragment.{mn.decode()}() @ 0x{code_off:x} (insns_sz={insns_sz}) -> return-void")
                    patched_cnt += 1
            if patched_cnt > 0:
                d[12:32] = hashlib.sha1(d[32:]).digest()
                struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xffffffff)
                return True
    return False

# Extract donor APK Sig Block 42 before repacking
with open(src_apk, "rb") as _df:
    _donor = _df.read()
_deocd = _donor.rfind(b"PK\x05\x06")
assert _deocd != -1, "Missing EOCD in NothingSettings.apk"
_, _dcd_off = struct.unpack_from("<II", _donor, _deocd + 12)
assert _donor[_dcd_off - 16 : _dcd_off] == b"APK Sig Block 42", "Missing APK Sig Block 42 in NothingSettings.apk"
_dblk_sz = struct.unpack_from("<Q", _donor, _dcd_off - 24)[0]
_sig_block = _donor[_dcd_off - 8 - _dblk_sz : _dcd_off]

patched = False
with zipfile.ZipFile(src_apk, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for zi in zin.infolist():
        data = zin.read(zi.filename)
        if not patched and zi.filename.endswith(".dex") and b"FingerprintSettings$FingerprintSettingsFragment;" in data:
            buf = bytearray(data)
            if patch_fp_npe(buf):
                data = bytes(buf)
                patched = True
        if zi.filename == "classes4.dex" and b"NtFingerprintEnrollEnrolling;" in data:
            buf = bytearray(data)
            c4_patched = 0
            # b0(): m1.getClass(); const/16 v1, 8; m1.setVisibility(v1)
            b0_seq = struct.pack("<10H", 0x2054, 0x0fd3, 0x106e, 0x4be2, 0x0000, 0x0113, 0x0008, 0x206e, 0x0769, 0x0010)
            # F2(): m1.getClass(); const/16 v1, 8; m1.setVisibility(v1)
            f2_m1_seq = struct.pack("<10H", 0x6054, 0x0fd3, 0x106e, 0x4be2, 0x0000, 0x0113, 0x0008, 0x206e, 0x0769, 0x0010)
            for label, seq in (("b0.m1", b0_seq), ("F2.m1", f2_m1_seq)):
                idx = buf.find(seq)
                if idx != -1:
                    buf[idx : idx + len(seq)] = b"\x00" * len(seq)
                    print(f"    Patched NtFingerprintEnrollEnrolling.{label} @ 0x{idx:x} -> nop ({len(seq)}B)")
                    c4_patched += 1
            # F2(): q1.getClass(); q1.setProgress(...)
            f2_q1_off = 0x12f48a
            if f2_q1_off + 16 <= len(buf) and struct.unpack_from("<H", buf, f2_q1_off)[0] == 0x6654:
                buf[f2_q1_off : f2_q1_off + 16] = b"\x00" * 16
                print(f"    Patched NtFingerprintEnrollEnrolling.F2.q1 @ 0x{f2_q1_off:x} -> nop (16B)")
                c4_patched += 1
            # S2() -> return-void (UDFPS LottieAnimationView q1 is null on side-mounted FP)
            s2_off = 0x12ee90
            if s2_off + 16 <= len(buf) and struct.unpack_from("<I", buf, s2_off + 12)[0] == 47:
                insns_sz = 47
                struct.pack_into("<H", buf, s2_off + 16, 0x000e)
                buf[s2_off + 18 : s2_off + 16 + insns_sz * 2] = b"\x00" * ((insns_sz - 1) * 2)
                print(f"    Patched NtFingerprintEnrollEnrolling.S2() @ 0x{s2_off:x} -> return-void")
                c4_patched += 1
            if c4_patched > 0:
                buf[12:32] = hashlib.sha1(buf[32:]).digest()
                struct.pack_into("<I", buf, 8, zlib.adler32(buf[12:]) & 0xffffffff)
                data = bytes(buf)
                patched = True
        if zi.filename.endswith(".so") and zi.compress_type == 0:
            hdr_end = zout.fp.tell() + 30 + len(zi.filename.encode("utf-8"))
            pad = (16384 - (hdr_end % 16384)) % 16384
            if pad:
                zi.extra = b"\x00" * pad
        zout.writestr(zi, data)

if patched:
    with open(tmp_apk, "rb") as _pf:
        _pb = bytearray(_pf.read())
    _peocd = _pb.rfind(b"PK\x05\x06")
    _, _pcd_off = struct.unpack_from("<II", _pb, _peocd + 12)
    struct.pack_into("<I", _pb, _peocd + 16, _pcd_off + len(_sig_block))
    with open(tmp_apk, "wb") as _of:
        _of.write(_pb[:_pcd_off])
        _of.write(_sig_block)
        _of.write(_pb[_pcd_off:])
    os.replace(tmp_apk, src_apk)
    print(f"    Preserved NothingSettings.apk APK Sig Block 42 ({len(_sig_block)} bytes)")
else:
    os.remove(tmp_apk)
    print("    WARN: FingerprintSettingsFragment.M3()/V3() not found in NothingSettings.apk")
SETPY
  sudo chown 0:0 "$NTSET_APK"
  sudo chmod 644 "$NTSET_APK"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$NTSET_APK" 2>/dev/null || true
  fi
  sudo rm -rf "$(dirname "$NTSET_APK")/oat" 2>/dev/null || true
fi
done

# 6.955c: Remove broken NTCamera (missing libcameradecision.so & INtCamSession HAL);
#         OpenCamera (/system/app/OpenCamera/OpenCamera.apk) is kept as the working camera.
for NTCAM_DIR in \
  "$ROOTFS/system_ext/priv-app/NTCamera" \
  "$ROOTFS/system/system_ext/priv-app/NTCamera"; do
  if [ -d "$NTCAM_DIR" ]; then
    echo "    Removing broken ${NTCAM_DIR#$ROOTFS} (keeping OpenCamera)"
    sudo rm -rf "$NTCAM_DIR"
  fi
done

# 6.955d: Remove RAM Plus (zram_loopback flash swap) from vendor fstab.qcom; keep fast RAM-only lz4 ZRAM (50%)
for FSTAB in "$ROOTFS/vendor/etc/fstab.qcom"; do
  if [ -f "$FSTAB" ]; then
    sudo python3 - "$FSTAB" << 'ZRPY'
import re, sys
path = sys.argv[1]
txt = open(path, "r", encoding="utf-8", errors="ignore").read()
out = []
changed = False
for line in txt.splitlines():
    if "/dev/block/zram0" in line and not line.strip().startswith("#"):
        new_line = re.sub(r",?zram_loopback_path=[^,\s]+", "", line)
        new_line = re.sub(r",?zram_loopback_size=[^,\s]+", "", new_line)
        new_line = new_line.replace("zramsize=100%", "zramsize=50%")
        if new_line != line:
            changed = True
            print(f"    Updated zram fstab line: {new_line.strip()}")
        out.append(new_line)
    else:
        out.append(line)
if changed:
    open(path, "w", encoding="utf-8", newline="\n").write("\n".join(out) + "\n")
ZRPY
  fi
done

# 6.955e: Ensure product.prop & system_ext.prop overrides also apply to duplicated /system/* copies
if [ -f "$ROOTFS/system/product/etc/build.prop" ]; then
  set_prop_file "$ROOTFS/system/product/etc/build.prop" "$ROOT_DIR/patches/props/product.prop"
fi
if [ -f "$ROOTFS/system/system_ext/etc/build.prop" ]; then
  set_prop_file "$ROOTFS/system/system_ext/etc/build.prop" "$ROOT_DIR/patches/props/system_ext.prop"
fi

# 6.955f: Patch NTGallery.apk isNothingDevice=true (fixes "not pre-installed, please install it first")
for NTGAL_APK in \
  "$ROOTFS/system_ext/priv-app/NTGallery/NTGallery.apk" \
  "$ROOTFS/system/system_ext/priv-app/NTGallery/NTGallery.apk"; do
  if [ -f "$NTGAL_APK" ]; then
    echo "    Patching ${NTGAL_APK#$ROOTFS} (isNothingDevice -> true)..."
    sudo python3 - "$NTGAL_APK" << 'GALPY'
import hashlib, os, struct, sys, zipfile, zlib

src_apk = sys.argv[1]
tmp_apk = src_apk + ".tmp"

def patch_gallery_device_check(d):
    s_sz, s_off = struct.unpack_from("<II", d, 56)
    t_sz, t_off = struct.unpack_from("<II", d, 64)
    m_sz, m_off = struct.unpack_from("<II", d, 88)
    c_sz, c_off = struct.unpack_from("<II", d, 96)

    def uleb(p):
        r = s = 0
        while True:
            b = d[p]; p += 1
            r |= (b & 0x7f) << s
            if not (b & 0x80): return r, p
            s += 7

    def rs(i):
        p = struct.unpack_from("<I", d, s_off + i * 4)[0]
        _, p = uleb(p)
        return d[p:d.index(b"\x00", p)]

    def rt(i):
        return rs(struct.unpack_from("<I", d, t_off + i * 4)[0])

    def rm(i):
        c, _, n = struct.unpack_from("<HHI", d, m_off + i * 8)
        return rt(c), rs(n)

    for i in range(c_sz):
        base = c_off + i * 32
        cidx = struct.unpack_from("<I", d, base)[0]
        if rt(cidx) != b"Lcom/nothing/gallery/g;":
            continue
        cd = struct.unpack_from("<I", d, base + 24)[0]
        if not cd:
            continue
        p = cd
        sf, p = uleb(p); inf, p = uleb(p); dm, p = uleb(p); vm, p = uleb(p)
        for _ in range(sf + inf):
            _, p = uleb(p); _, p = uleb(p)
        midx = 0
        for _ in range(dm):
            diff, p = uleb(p); midx += diff
            _, p = uleb(p); co, p = uleb(p)
            _, mn = rm(midx)
            if mn == b"<init>" and co:
                insns_sz = struct.unpack_from("<I", d, co + 12)[0]
                ws = struct.unpack_from(f"<{insns_sz}H", d, co + 16)
                # Pattern: const/4 v0, #1 (0x1012); goto +2 (0x0228); const/4 v0, #0 (0x0012); iput-boolean v0, v3, isNothingDevice (0x305c)
                for j in range(len(ws) - 4):
                    if ws[j] == 0x1012 and ws[j+1] == 0x0228 and ws[j+2] == 0x0012 and ws[j+3] == 0x305c:
                        struct.pack_into("<H", d, co + 16 + (j + 2) * 2, 0x1012)
                        d[12:32] = hashlib.sha1(d[32:]).digest()
                        struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xffffffff)
                        print(f"    Patched NTGallery g.<init> isNothingDevice @ 0x{co + 16 + (j + 2) * 2:x} (0x0012 -> 0x1012)")
                        return True
    return False

with open(src_apk, "rb") as _df:
    _donor = _df.read()
_deocd = _donor.rfind(b"PK\x05\x06")
assert _deocd != -1, "Missing EOCD in NTGallery.apk"
_, _dcd_off = struct.unpack_from("<II", _donor, _deocd + 12)
assert _donor[_dcd_off - 16 : _dcd_off] == b"APK Sig Block 42", "Missing APK Sig Block 42 in NTGallery.apk"
_dblk_sz = struct.unpack_from("<Q", _donor, _dcd_off - 24)[0]
_sig_block = _donor[_dcd_off - 8 - _dblk_sz : _dcd_off]

patched = False
with zipfile.ZipFile(src_apk, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for zi in zin.infolist():
        data = zin.read(zi.filename)
        if not patched and zi.filename.endswith(".dex") and b"Lcom/nothing/gallery/g;" in data:
            buf = bytearray(data)
            if patch_gallery_device_check(buf):
                data = bytes(buf)
                patched = True
        if zi.filename.endswith(".so") and zi.compress_type == 0:
            hdr_end = zout.fp.tell() + 30 + len(zi.filename.encode("utf-8"))
            pad = (16384 - (hdr_end % 16384)) % 16384
            if pad:
                zi.extra = b"\x00" * pad
        zout.writestr(zi, data)

if patched:
    with open(tmp_apk, "rb") as _pf:
        _pb = bytearray(_pf.read())
    _peocd = _pb.rfind(b"PK\x05\x06")
    _, _pcd_off = struct.unpack_from("<II", _pb, _peocd + 12)
    struct.pack_into("<I", _pb, _peocd + 16, _pcd_off + len(_sig_block))
    with open(tmp_apk, "wb") as _of:
        _of.write(_pb[:_pcd_off])
        _of.write(_sig_block)
        _of.write(_pb[_pcd_off:])
    os.replace(tmp_apk, src_apk)
    print(f"    Preserved NTGallery.apk APK Sig Block 42 ({len(_sig_block)} bytes)")
else:
    os.remove(tmp_apk)
    print("    WARN: NTGallery g.<init> isNothingDevice pattern not found")
GALPY
    sudo chown 0:0 "$NTGAL_APK"
    sudo chmod 644 "$NTGAL_APK"
    if command -v setfattr >/dev/null 2>&1; then
      sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$NTGAL_APK" 2>/dev/null || true
    fi
    sudo rm -rf "$(dirname "$NTGAL_APK")/oat" 2>/dev/null || true
  fi
done

# 6.955g: Fix Phh-Treble rw-system.sh forcing optical FOD & wiping M51 /vendor/overlay
RW_SYS="$ROOTFS/system/system/bin/rw-system.sh"
if [ -f "$RW_SYS" ]; then
  sudo python3 - "$RW_SYS" << 'RWPY'
import sys
path = sys.argv[1]
txt = open(path, "r", encoding="utf-8", errors="ignore").read()
repls = [
    ("setprop persist.sys.phh.fod.samsung true", "setprop persist.sys.phh.fod.samsung false"),
    ('mount -o bind /system/mystic/vo /vendor/overlay || true', '# disabled for M51: mount -o bind /system/mystic/vo /vendor/overlay || true'),
    ('mount -o bind /mnt/phh/empty_dir "/vendor/overlay" || true', '# disabled for M51: mount -o bind /mnt/phh/empty_dir "/vendor/overlay" || true'),
    ('mount -o bind /system/phh/empty /vendor/overlay', '# disabled for M51: mount -o bind /system/phh/empty /vendor/overlay'),
]
changed = 0
for old, new in repls:
    if old in txt and f"# disabled for M51: {old}" not in txt:
        txt = txt.replace(old, new)
        changed += 1
if changed:
    open(path, "w", encoding="utf-8", newline="\n").write(txt)
print(f"    Patched rw-system.sh ({changed} M51 FOD/overlay fix(es))")
RWPY
  sudo chmod 755 "$RW_SYS"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$RW_SYS" 2>/dev/null || true
  fi
fi

# 6.955h: Add M51 boot defaults script (disable QS blur lag, enforce RAM Plus off, FOD off)
M51_DEF_SH="$ROOTFS/system/system/bin/m51_defaults.sh"
M51_DEF_RC="$ROOTFS/system/system/etc/init/m51_defaults.rc"
sudo tee "$M51_DEF_SH" >/dev/null << 'DEFSH'
#!/system/bin/sh
# Galaxy M51 NothingOS 5.0 runtime defaults (overrides stale /data/property values)
setprop persist.sys.zramwriteback_enable false
setprop persist.sys.zram_force_writeback false
setprop persist.sys.zramwriteback_size 0
setprop persist.sys.phh.fod.samsung false
setprop persist.sys.sf.disable_blurs 1
settings put global disable_window_blurs 1
DEFSH
sudo chown 0:2000 "$M51_DEF_SH"
sudo chmod 755 "$M51_DEF_SH"
sudo tee "$M51_DEF_RC" >/dev/null << 'DEFRC'
on property:sys.boot_completed=1
    exec u:r:shell:s0 root root -- /system/bin/m51_defaults.sh
DEFRC
sudo chown 0:0 "$M51_DEF_RC"
sudo chmod 644 "$M51_DEF_RC"
if command -v setfattr >/dev/null 2>&1; then
  sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$M51_DEF_SH" "$M51_DEF_RC" 2>/dev/null || true
fi
echo "    Installed /system/bin/m51_defaults.sh + /system/etc/init/m51_defaults.rc"

# 6.955i: Strip dead android.hardware.biometrics.face HAL from vendor VINTF manifest
#         (eliminates repeating 1-second IVirtualHal/virtual binder stall loop in system_server)
V_MANIFEST="$ROOTFS/vendor/etc/vintf/manifest.xml"
if [ -f "$V_MANIFEST" ]; then
  sudo python3 - "$V_MANIFEST" << 'VMPY'
import re, sys
path = sys.argv[1]
txt = open(path, "r", encoding="utf-8", errors="ignore").read()
new_txt, n = re.subn(
    r'\s*<hal format="hidl">\s*<name>android\.hardware\.biometrics\.face</name>.*?</hal>',
    '',
    txt,
    flags=re.S,
)
if n:
    open(path, "w", encoding="utf-8", newline="\n").write(new_txt)
    print(f"    Removed {n} dead android.hardware.biometrics.face entry from vendor manifest.xml")
else:
    print("    No dead android.hardware.biometrics.face entry found in vendor manifest.xml")
VMPY
fi

# 6.955j: Fix odm model + ensure build.prop files are world-readable (0644)
if [ -f "$ROOTFS/odm/etc/build.prop" ]; then
  set_single_prop "$ROOTFS/odm/etc/build.prop" "ro.product.odm.model" "SM-M515F"
fi
for BP in "$SYS_PROP" "$SYSEXT_PROP" "$PROD_PROP" "$VEND_PROP" "$ROOTFS/system/product/etc/build.prop" "$ROOTFS/system/system_ext/etc/build.prop" "$ROOTFS/odm/etc/build.prop"; do
  if [ -f "$BP" ]; then
    sudo chmod 644 "$BP"
  fi
done

echo "==> [6.96/7] Patching vendor composer@2.4-service to skip unknown Android 17 commands (0x8000000)..."
COMP_BIN="$ROOTFS/vendor/bin/hw/android.hardware.graphics.composer@2.4-service"
if [ -f "$COMP_BIN" ]; then
  sudo python3 - "$COMP_BIN" << 'CMPY'
import struct, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())
# At 0x18d88: tbz w0, #0, 0x18e6c (0x36000720) aborts the frame command queue on unknown cmd 0x8000000.
# Replace with nop (0xd503201f) so the loop advances past payload and processes the next command cleanly.
off = 0x18d88
if off + 4 <= len(d) and struct.unpack_from("<I", d, off)[0] == 0x36000720:
    struct.pack_into("<I", d, off, 0xd503201f)
    print(f"    Patched composer@2.4-service unknown-cmd abort @ {hex(off)} -> nop")
else:
    raise AssertionError(f"Unexpected insn at {hex(off)}: {hex(struct.unpack_from('<I', d, off)[0])}")
open(path, "wb").write(d)
CMPY
  sudo chown 0:2000 "$COMP_BIN"
  sudo chmod 755 "$COMP_BIN"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:hal_graphics_composer_default_exec:s0" "$COMP_BIN" 2>/dev/null || true
  fi
fi

echo "==> [7/7] Verifying zygote64 & key anti-bootloop properties..."
if sudo grep -q "^ro.zygote=zygote64_32" "$VEND_PROP"; then
  echo "ERROR: vendor/build.prop still has zygote64_32!" >&2
  exit 1
fi
echo "    vendor ro.zygote = $(sudo grep '^ro.zygote=' "$VEND_PROP" | head -n1)"
echo "    system abilist   = $(sudo grep '^ro.system.product.cpu.abilist=' "$SYS_PROP" | head -n1)"
echo "    sysext fp aidl   = $(sudo grep '^vendor.fingerprint.aidl.support=' "$SYSEXT_PROP" | head -n1)"
echo "    product bpf kver = $(sudo grep '^ro.bpf.kver_override=' "$PROD_PROP" | head -n1)"
echo "==> Patching complete!"
