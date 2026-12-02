#!/usr/bin/env bash
set -euo pipefail

# Performance tuning for ROCK 3A Android 11 image.
# Applies verified kernel, DTS, PowerHAL, init, F2FS, toolchain, ART, and LMKD tweaks.
# Idempotent: safe to re-run on an existing source tree.

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../config/rock3a.env
source "${ROOT_DIR}/config/rock3a.env"

: "${SOURCE_DIR:=${ROOT_DIR}/source}"
case "${SOURCE_DIR}" in
  /*) ;;
  *) SOURCE_DIR="${ROOT_DIR}/${SOURCE_DIR}" ;;
esac

cd "${SOURCE_DIR}"

# ============================================================
# 1. Kernel: SCHEDUTIL, Mali debug off, BBR+FQ, PSI, ThinLTO, no CFQ
# ============================================================
kcfg="${SOURCE_DIR}/kernel/configs/rockchip/rock_3a.config"
if [[ -f "${kcfg}" ]]; then
  python3 - "${kcfg}" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
lines = p.read_text(encoding="utf-8").splitlines()

# Remove invalid/non-RK3568 4.19 symbols added by older tuning runs.
drop = {"CONFIG_GENERIC_CPUFREQ_CPU0=y", "CONFIG_ARM64_CPUFREQ_CPPC=y"}
lines = [l for l in lines if l not in drop]

desired = [
    "CONFIG_SCHED_SCHEDUTIL=y",
    "CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y",
    "CONFIG_CPUFREQ_DT=y",
    "CONFIG_CPUFREQ_STATS=y",
    "CONFIG_ARM_BIG_LITTLE_CPUFREQ=y",
    "# CONFIG_MALI_BIFROST_DEBUG is not set",
    "# CONFIG_MALI_BIFROST_ENABLE_TRACE is not set",
    "# CONFIG_MALI_BIFROST_FENCE_DEBUG is not set",
    "# CONFIG_MALI_BIFROST_GATOR_SUPPORT is not set",
    "# CONFIG_MALI_BIFROST_SYSTEM_TRACE is not set",
    "# CONFIG_DEBUG_LIST is not set",
    "# CONFIG_DEBUG_INFO is not set",
    "CONFIG_TCP_CONG_BBR=y",
    "CONFIG_NET_SCH_FQ=y",
    "CONFIG_DEFAULT_BBR=y",
    "CONFIG_PSI=y",
    "CONFIG_MQ_IOSCHED_DEADLINE=y",
    "CONFIG_DEFAULT_DEADLINE=y",
    "# CONFIG_IOSCHED_CFQ is not set",
    "# CONFIG_CFQ_GROUP_IOSCHED is not set",
    "CONFIG_LTO_CLANG=y",
    "CONFIG_THINLTO=y",
]

existing = set(lines)
added = []
for item in desired:
    if item not in existing:
        lines.append(item)
        added.append(item)

if added:
    p.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"tune: kernel rock_3a.config updated (+{len(added)} options)")
PY
fi

# ============================================================
# 2. DTS: eMMC HS200 + disable phantom DSI1/polling touchscreen
# ============================================================
radxa_dtsi="${SOURCE_DIR}/kernel/arch/arm64/boot/dts/rockchip/rk3568-radxa-3A.dtsi"
if [[ -f "${radxa_dtsi}" ]]; then
  python3 - "${radxa_dtsi}" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
old = "&sdhci {\n\tbus-width = <8>;\n\tsupports-emmc;"
new = "&sdhci {\n\tbus-width = <8>;\n\tsupports-emmc;\n\tmmc-hs200-1_8v;"
if "mmc-hs200-1_8v;" not in text and old in text:
    p.write_text(text.replace(old, new, 1), encoding="utf-8")
    print("tune: enabled mmc-hs200-1_8v on &sdhci (eMMC)")
PY
fi

rock3a_dts="${SOURCE_DIR}/kernel/arch/arm64/boot/dts/rockchip/rk3568-rock-3a.dts"
if [[ -f "${rock3a_dts}" ]]; then
  if grep -q '^#include "radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi"' "${rock3a_dts}"; then
    sed -i 's|^#include "radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi"|// RADXOID: disabled phantom DSI1/polling touch for HDMI default\n// #include "radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi"|' "${rock3a_dts}"
    echo "tune: disabled phantom DSI1/polling touchscreen in rk3568-rock-3a.dts"
  fi
fi

# ============================================================
# 3. Power HAL: keep schedutil in interactive() & silence debug spam
# ============================================================
power_cpp="${SOURCE_DIR}/hardware/rockchip/power_aidl/Power.cpp"
if [[ -f "${power_cpp}" ]]; then
  python3 - "${power_cpp}" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
orig = text
text = text.replace("#define DEBUG_EN 1", "#define DEBUG_EN 0")
text = text.replace('sysfs_write(CPU_CLUST0_GOV_PATH, "interactive");', 'sysfs_write(CPU_CLUST0_GOV_PATH, "schedutil");')
text = text.replace('sysfs_write(CPU_CLUST1_GOV_PATH, "interactive");', 'sysfs_write(CPU_CLUST1_GOV_PATH, "schedutil");')
text = text.replace('on?"powersave":"interactive"', 'on?"powersave":"schedutil"')
if text != orig:
    p.write_text(text, encoding="utf-8")
    print("tune: Power.cpp patched (schedutil preserved, DEBUG_EN=0)")
PY
fi

# ============================================================
# 4. Init: fix GPU devfreq path, schedutil rate limits, cpuset, VM, BBR
# ============================================================
init_rk30="${SOURCE_DIR}/device/rockchip/common/init.rk30board.rc"
if [[ -f "${init_rk30}" ]] && grep -q 'scaling_governor interactive' "${init_rk30}"; then
  sed -i 's|write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor interactive|write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor schedutil|' "${init_rk30}"
  echo "tune: init.rk30board.rc post-boot governor -> schedutil"
fi

init_356x="${SOURCE_DIR}/device/rockchip/rk356x/init.rk356x.rc"
if [[ -f "${init_356x}" ]]; then
  python3 - "${init_356x}" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
orig = text

text = text.replace("ff400000.gpu", "fde60000.gpu")
text = text.replace(
    "    write /sys/devices/system/cpu/cpufreq/policy0/interactive/target_loads 65",
    "    write /sys/devices/system/cpu/cpufreq/schedutil/up_rate_limit_us 500\n"
    "    write /sys/devices/system/cpu/cpufreq/schedutil/down_rate_limit_us 20000",
)
text = text.replace("    write /dev/cpuset/background/cpus 0-2", "    write /dev/cpuset/background/cpus 0")
text = text.replace("    write /dev/cpuset/system-background/cpus 0-2", "    write /dev/cpuset/system-background/cpus 0-1")

marker = "# RADXOID_VM_BBR_TUNING"
if marker not in text:
    text += (
        f"\n{marker}\n"
        "on property:sys.boot_completed=1\n"
        "    write /proc/sys/vm/page-cluster 0\n"
        "    write /proc/sys/vm/vfs_cache_pressure 60\n"
        "    write /proc/sys/vm/dirty_background_ratio 5\n"
        "    write /proc/sys/vm/dirty_ratio 20\n"
        "    write /proc/sys/vm/extra_free_kbytes 24300\n"
        "    write /proc/sys/net/core/default_qdisc fq\n"
        "    write /proc/sys/net/ipv4/tcp_congestion_control bbr\n"
    )

if text != orig:
    p.write_text(text, encoding="utf-8")
    print("tune: init.rk356x.rc updated (fde60000.gpu, schedutil, cpuset, VM, BBR)")
PY
fi

tune_io="${SOURCE_DIR}/device/rockchip/common/init.tune_io.rc"
if [[ -f "${tune_io}" ]] && ! grep -q 'RADXOID_IO_TUNED' "${tune_io}"; then
  cat > "${tune_io}" <<'EOF'
# RADXOID_IO_TUNED
on late-fs
    # boot time fs tune (microSD mmcblk0 + eMMC mmcblk2 + dm-0..4)
    write /sys/block/mmcblk0/queue/iostats 0
    write /sys/block/mmcblk0/queue/add_random 0
    write /sys/block/mmcblk0/queue/read_ahead_kb 2048
    write /sys/block/mmcblk0/queue/nr_requests 256
    write /sys/block/mmcblk2/queue/iostats 0
    write /sys/block/mmcblk2/queue/add_random 0
    write /sys/block/mmcblk2/queue/read_ahead_kb 2048
    write /sys/block/mmcblk2/queue/nr_requests 256
    write /sys/block/dm-0/queue/read_ahead_kb 2048
    write /sys/block/dm-1/queue/read_ahead_kb 2048
    write /sys/block/dm-2/queue/read_ahead_kb 2048
    write /sys/block/dm-3/queue/read_ahead_kb 2048
    write /sys/block/dm-4/queue/read_ahead_kb 2048

on property:sys.boot_completed=1
    # post-boot fs tune
    write /sys/block/mmcblk0/queue/read_ahead_kb 256
    write /sys/block/mmcblk0/queue/nr_requests 128
    write /sys/block/mmcblk2/queue/read_ahead_kb 256
    write /sys/block/mmcblk2/queue/nr_requests 128
    write /sys/block/dm-0/queue/read_ahead_kb 256
    write /sys/block/dm-1/queue/read_ahead_kb 256
    write /sys/block/dm-2/queue/read_ahead_kb 256
    write /sys/block/dm-3/queue/read_ahead_kb 256
    write /sys/block/dm-4/queue/read_ahead_kb 256
EOF
  echo "tune: init.tune_io.rc updated for mmcblk0 + mmcblk2 + dm-0..4"
fi

# ============================================================
# 5. F2FS /data: remove dirsync & synchronous discard
# ============================================================
rebuild_fstab="${SOURCE_DIR}/device/rockchip/common/build/rockchip/RebuildFstab.mk"
if [[ -f "${rebuild_fstab}" ]] && grep -q 'sync_flags := ,dirsync' "${rebuild_fstab}"; then
  sed -i 's/sync_flags := ,dirsync/sync_flags := none/' "${rebuild_fstab}"
  echo "tune: removed ,dirsync from RebuildFstab.mk"
fi

fstab_in="${SOURCE_DIR}/device/rockchip/common/scripts/fstab_tools/fstab.in"
if [[ -f "${fstab_in}" ]] && grep -q 'by-name/userdata /data f2fs.*,discard,' "${fstab_in}"; then
  sed -i '/by-name\/userdata \/data f2fs/s/,discard,/,nodiscard,/' "${fstab_in}"
  echo "tune: switched /data f2fs mount from discard to nodiscard"
fi

# ============================================================
# 6. Toolchain (armv8-2a), ART/dexpreopt, LMKD PSI, no-RIL, perf XML
# ============================================================
rk356x_bcfg="${SOURCE_DIR}/device/rockchip/rk356x/BoardConfig.mk"
if [[ -f "${rk356x_bcfg}" ]] && grep -q '^TARGET_ARCH_VARIANT := armv8-a$' "${rk356x_bcfg}"; then
  sed -i 's/^TARGET_ARCH_VARIANT := armv8-a$/TARGET_ARCH_VARIANT := armv8-2a/' "${rk356x_bcfg}"
  echo "tune: TARGET_ARCH_VARIANT -> armv8-2a (Cortex-A55)"
fi

bcfg="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/BoardConfig.mk"
if [[ -f "${bcfg}" ]]; then
  sed -i '/^TARGET_GLOBAL_PROPERTY_OVERRIDES /d; /^# RADXOID_PERFORMANCE_TUNED$/d' "${bcfg}"
  sed -i 's/^BOARD_GSENSOR_MXC6655XA_SUPPORT := true$/BOARD_GSENSOR_MXC6655XA_SUPPORT := false/' "${bcfg}"
fi

dmk="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/rk356x_rock_3a_r.mk"
if [[ -f "${dmk}" ]]; then
  sed -i '/^PRODUCT_DEXPREOPT_PROFILE_GUIDED_OPTIMIZATION/d; /^PRODUCT_DEXPREOPT_SPEED_APPS_FILTER/d' "${dmk}"
  if ! grep -q '^PRODUCT_DEXPREOPT_SPEED_APPS' "${dmk}"; then
    printf '\nPRODUCT_DEXPREOPT_SPEED_APPS += \\\n    SystemUI \\\n    Settings \\\n    Launcher3QuickStep \\\n    LatinIME \\\n    PackageInstaller\n' >> "${dmk}"
  fi
  if ! grep -q '^WITH_DEXPREOPT' "${dmk}"; then
    echo "WITH_DEXPREOPT := true" >> "${dmk}"
  fi
  if ! grep -q 'RADXOID_ART_LMK_NORIL_APPLIED' "${dmk}"; then
    cat >> "${dmk}" <<'EOF'

# RADXOID_ART_LMK_NORIL_APPLIED
PRODUCT_SYSTEM_SERVER_COMPILER_FILTER := speed
PRODUCT_PROPERTY_OVERRIDES += \
    ro.boot.noril=true \
    ro.radio.noril=true \
    ro.factory.without_battery=true \
    ro.audio.monitorOrientation=false \
    wifi.supplicant_scan_interval=180 \
    ro.lmk.use_psi=true \
    ro.lmk.psi_partial_stall_ms=70 \
    ro.lmk.psi_complete_stall_ms=700 \
    ro.lmk.kill_heaviest_task=true \
    ro.lmk.kill_timeout_ms=100 \
    ro.lmk.swap_free_low_percentage=10 \
    ro.lmk.thrashing_limit=100 \
    ro.lmk.thrashing_limit_decay=10
EOF
    echo "tune: added ART system_server speed, LMKD PSI, and no-RIL/Wi-Fi properties"
  fi
fi

perf_xml="${SOURCE_DIR}/device/rockchip/rk356x/package_performance.xml"
if [[ -f "${perf_xml}" ]] && ! grep -q 'com.retroarch' "${perf_xml}"; then
  sed -i '/<\/performance-package>/i\
<app package="com.retroarch" mode="1"/>\
<app package="com.retroarch.aarch64" mode="1"/>\
<app package="org.ppsspp.ppsspp" mode="1"/>\
<app package="org.ppsspp.ppssppgold" mode="1"/>\
<app package="org.dolphinemu.dolphinemu" mode="1"/>\
<app package="com.github.stenzek.duckstation" mode="1"/>\
<app package="xyz.aethersx2.android" mode="1"/>\
<app package="com.limelight" mode="1"/>' "${perf_xml}"
  echo "tune: added emulators & streaming apps to package_performance.xml"
fi

echo "Performance tuning complete."
