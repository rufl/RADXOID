#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

ENV_FILE="${ROCK3A_ENV:-rock3a}"
case "${ENV_FILE}" in
  rock3a) ENV_FILE="${ROOT_DIR}/config/rock3a.env" ;;
  lean)   ENV_FILE="${ROOT_DIR}/config/rock3a-lean.env" ;;
  *) ENV_FILE="${ENV_FILE}" ;;
esac
[[ -f "${ENV_FILE}" ]] || { echo "env file missing: ${ENV_FILE}" >&2; exit 1; }
# shellcheck source=../config/rock3a.env
source "${ENV_FILE}"

: "${SOURCE_DIR:=${ROOT_DIR}/source}"
case "${SOURCE_DIR}" in
  /*) ;;
  *) SOURCE_DIR="${ROOT_DIR}/${SOURCE_DIR}" ;;
esac

# Fail fast if 'file' is missing: Rockchip pack_resource.sh and Radxa
# android-gpt.sh rely on it (without 'file', super.img is written into gpt.img
# still in Android sparse format and cannot boot).
command -v file >/dev/null 2>&1 || {
  echo "ERROR: 'file' command is missing. Rebuild the Docker builder image (Dockerfile installs 'file' and 'android-sdk-libsparse-utils')." >&2
  exit 1
}

cd "${SOURCE_DIR}"
[[ -f build/envsetup.sh ]] || { echo "source tree is not prepared; run scripts/prepare.sh" >&2; exit 1; }
[[ -x ./build.sh ]] || { echo "Rockchip build.sh is missing" >&2; exit 1; }

build_args=(${BUILD_ARGS:--UACKup})

# Fixup: the AOSP-11-era clang-tidy invocation trips cert-dcl37-c/dcl51-cpp
# on reserved identifiers from system headers (newer host clang than the BSP
# was tested with) and only breaks external/usb_modeswitch/usb_dongle.
# Tidy is a host-side lint; disabling it for this module changes no output.
tidy_mk="${SOURCE_DIR}/external/usb_modeswitch/usb_dongle/Android.mk"
if [[ -f "${tidy_mk}" ]] && grep -q '^LOCAL_TIDY := true$' "${tidy_mk}"; then
  sed -i 's/^LOCAL_TIDY := true$/LOCAL_TIDY := false/' "${tidy_mk}"
  echo "fixup: LOCAL_TIDY disabled for usb_dongle"
fi

# Fixup (CRITICAL FOR SD/eMMC BOOT):
# The upstream rk356x_rock_3a_r BoardConfig defaults to BOARD_USES_SPI_NVME_BOOT := true,
# which omits the uboot partition from parameter.txt/gpt.img, hardcodes
# androidboot.boot_devices=3c0800000.pcie in dtbo.img, and builds radxa_rock_3a
# U-Boot (which excludes &sdmmc0 from SPL boot order, hardcodes "nvme 0", and
# creates a 5 MiB uboot.img). Switch to SD/eMMC boot with radxa_rock_3a_toybrick
# U-Boot (which includes &sdmmc0, fits in uboot:4M, disables U-Boot OP-TEE
# client for SD cards without RPMB, and keeps CONFIG_RADXA=y for first-boot
# recovery userdata resize).
rcfg="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/BoardConfig.mk"
if [[ -f "${rcfg}" ]]; then
  if grep -q '^BOARD_USES_SPI_NVME_BOOT := true$' "${rcfg}"; then
    sed -i 's/^BOARD_USES_SPI_NVME_BOOT := true$/BOARD_USES_SPI_NVME_BOOT := false/' "${rcfg}"
    echo "fixup: BOARD_USES_SPI_NVME_BOOT -> false (SD/eMMC boot)"
  fi
  if grep -q '^PRODUCT_UBOOT_CONFIG := rk3568$' "${rcfg}"; then
    sed -i "s/^PRODUCT_UBOOT_CONFIG := rk3568$/PRODUCT_UBOOT_CONFIG := ${PRODUCT_UBOOT_CONFIG:-radxa_rock_3a_toybrick}/" "${rcfg}"
    echo "fixup: PRODUCT_UBOOT_CONFIG -> ${PRODUCT_UBOOT_CONFIG:-radxa_rock_3a_toybrick}"
  fi
  # Kernel grew via rock_3a.config; keep recovery partition at 128 MiB.
  if grep -q '^BOARD_RECOVERYIMAGE_PARTITION_SIZE := 114552832$' "${rcfg}"; then
    sed -i 's/^BOARD_RECOVERYIMAGE_PARTITION_SIZE := 114552832$/BOARD_RECOVERYIMAGE_PARTITION_SIZE := 134217728/' "${rcfg}"
    echo "fixup: recovery partition 114552832 -> 134217728 (8KiB headroom)"
  fi
fi

# Fixup (eMMC + SD userdata expansion in recovery):
# Radxa's adj_userdata() passes minor(st.st_rdev) to 'parted resizepart', which
# breaks on mmcblk1/mmcblk2 because CONFIG_MMC_BLOCK_MINORS=32 offsets minors
# by 32*index. Parse the partition number suffix after 'p' for mmcblk*/nvme*.
vendor_c="${SOURCE_DIR}/bootable/recovery/install/vendor.c"
if [[ -f "${vendor_c}" ]] && grep -q 'asprintf(&part_num, "%d", minor(st.st_rdev));' "${vendor_c}" && ! grep -q 'RADXOID_PART_NUM_FIX' "${vendor_c}"; then
  python3 - "${vendor_c}" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
old = '        len = asprintf(&part_num, "%d", minor(st.st_rdev));'
new = (
    '        /* RADXOID_PART_NUM_FIX: mmcblk1/mmcblk2 minors are offset by 32*idx. */\n'
    '        const char *p_sep = strrchr(dev_name, \'p\');\n'
    '        if (p_sep && isdigit((unsigned char)p_sep[1])) {\n'
    '            len = asprintf(&part_num, "%s", p_sep + 1);\n'
    '        } else {\n'
    '            len = asprintf(&part_num, "%d", minor(st.st_rdev));\n'
    '        }'
)
assert old in text, "expected pattern not found in vendor.c"
p.write_text(text.replace(old, new, 1), encoding="utf-8")
PY
  echo "fixup: recovery adj_userdata() partition-number parsing fixed for SD + eMMC"
fi

# Performance: SCHEDUTIL governor — better CPU utilization under sustained
# load and lower jitter for emulation. Replaces INTERACTIVE. Requires a
# kernel rebuild (rock_3a.config is the board-specific fragment, applied
# after rockchip_defconfig so it wins).
kcfg="${SOURCE_DIR}/kernel/configs/rockchip/rock_3a.config"
if [[ -f "${kcfg}" ]] && ! grep -q '^CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y$' "${kcfg}"; then
  printf '\nCONFIG_SCHED_SCHEDUTIL=y\nCONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y\n' >> "${kcfg}"
  echo "fixup: kernel governor -> SCHEDUTIL (rock_3a.config)"
fi

# ART: preoptimize boot-critical apps with speed-profile for faster launch
# and smoother animations; no framework changes.
dmk="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/rk356x_rock_3a_r.mk"
if [[ -f "${dmk}" ]] && ! grep -q '^PRODUCT_DEXPREOPT_SPEED_APPS' "${dmk}"; then
  printf '\nPRODUCT_DEXPREOPT_SPEED_APPS += \\\n    SystemUI \\\n    Settings \\\n    Launcher3QuickStep\n' >> "${dmk}"
  echo "fixup: dexpreopt speed-profile for SystemUI/Settings/Launcher3QuickStep"
fi

qol_marker="# RADXOID_QOL_APPLIED"
if [[ -f "${dmk}" ]] && ! grep -q "^${qol_marker}$" "${dmk}"; then
  cat >> "${dmk}" <<'EOF'

# RADXOID_QOL_APPLIED
# Skip the unused Android setup wizard on this dedicated board image.
PRODUCT_PROPERTY_OVERRIDES += ro.setupwizard.mode=DISABLED
# Preoptimize the built-in keyboard and package installer for faster first use.
PRODUCT_DEXPREOPT_SPEED_APPS += \
    LatinIME \
    PackageInstaller
EOF
  echo "fixup: board QOL defaults and first-use app preoptimization"
fi

settings_overlay="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/overlay/frameworks/base/packages/SettingsProvider/res/values/defaults.xml"
if [[ -f "${settings_overlay}" ]] && ! grep -q 'RADXOID_QOL_SETTINGS_APPLIED' "${settings_overlay}"; then
  sed -i '/<\/resources>/i\
    <!-- RADXOID_QOL_SETTINGS_APPLIED: comfortable HDMI mouse default. -->\
    <integer name="def_pointer_speed">1</integer>\
    <bool name="def_notification_pulse">false</bool>\
    <bool name="def_notification_bubbles">false</bool>' "${settings_overlay}"
  echo "fixup: pointer speed -> 1; notification pulse/bubbles disabled"
fi

# Debloat: removes GMS, telephony/TV/print/carrier and optional apps
# for the lean/gaming flavor while keeping boot-critical Android 11 packages.
if [[ "${ROCK3A_ENV:-rock3a}" == "lean" ]]; then
  "${ROOT_DIR}/scripts/debloat.sh"
fi

# Performance tuning: kernel SCHEDUTIL, post-boot governor, valid dexpreopt.
"${ROOT_DIR}/scripts/tune-performance.sh"

if [[ -n "${BUILD_JOBS:-}" ]]; then
  export MAKEFLAGS="-j${BUILD_JOBS}"
fi
if [[ -n "${CCACHE_DIR:-}" ]]; then
  mkdir -p "${CCACHE_DIR}"
  export CCACHE_DIR
fi

# AOSP envsetup.sh references $ZSH_VERSION unguarded; incompatible with `set -u`.
set +u
# shellcheck source=../source/build/envsetup.sh
source build/envsetup.sh
lunch "${PRODUCT_NAME}-${TARGET_BUILD_VARIANT}"
export TARGET_PRODUCT="${PRODUCT_NAME}"
export TARGET_BUILD_VARIANT="${TARGET_BUILD_VARIANT}"
./build.sh "${build_args[@]}"
set -u

gpt_img="${SOURCE_DIR}/rockdev/Image-${PRODUCT_NAME}/gpt.img"
if [[ -f "${gpt_img}" ]]; then
  python3 "${ROOT_DIR}/scripts/verify-gpt-image.py" "${gpt_img}"
fi

echo "Images are under ${SOURCE_DIR}/IMAGE"
