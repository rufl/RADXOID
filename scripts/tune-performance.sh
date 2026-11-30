#!/usr/bin/env bash
set -euo pipefail

# Performance tuning for ROCK 3A Android 11 lean image.
# Applies only verified kernel, init, and AOSP 11 build tweaks.
# Idempotent: cleans up legacy no-op BoardConfig properties and re-applies cleanly.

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
# 1. Kernel: SCHEDUTIL governor and cpufreq support
# ============================================================
kcfg="${SOURCE_DIR}/kernel/configs/rockchip/rock_3a.config"
if [[ -f "${kcfg}" ]]; then
  # Remove invalid/non-RK3568 4.19 symbols added by older tuning runs.
  sed -i '/^CONFIG_GENERIC_CPUFREQ_CPU0=y$/d; /^CONFIG_ARM64_CPUFREQ_CPPC=y$/d' "${kcfg}"
  if ! grep -q '^CONFIG_SCHED_SCHEDUTIL=y$' "${kcfg}"; then
    echo "CONFIG_SCHED_SCHEDUTIL=y" >> "${kcfg}"
  fi
  if ! grep -q '^CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y$' "${kcfg}"; then
    echo "CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y" >> "${kcfg}"
    echo "tune: kernel governor -> SCHEDUTIL"
  fi
  if ! grep -q '^CONFIG_CPUFREQ_DT=y$' "${kcfg}"; then
    echo "CONFIG_CPUFREQ_DT=y" >> "${kcfg}"
    echo "tune: CPUFREQ_DT enabled"
  fi
  if ! grep -q '^CONFIG_CPUFREQ_STATS=y$' "${kcfg}"; then
    echo "CONFIG_CPUFREQ_STATS=y" >> "${kcfg}"
    echo "tune: CPUFREQ_STATS enabled"
  fi
fi

# ============================================================
# 2. Init: keep schedutil active after sys.boot_completed=1
# ============================================================
init_rc="${SOURCE_DIR}/device/rockchip/common/init.rk30board.rc"
if [[ -f "${init_rc}" ]] && grep -q 'scaling_governor interactive' "${init_rc}"; then
  sed -i 's|write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor interactive|write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor schedutil|' "${init_rc}"
  echo "tune: init.rk30board.rc post-boot governor -> schedutil"
fi

# ============================================================
# 3. ART/dexpreopt: valid AOSP 11 variables only
# ============================================================
dmk="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/rk356x_rock_3a_r.mk"
if [[ -f "${dmk}" ]]; then
  # Clean up nonexistent Make variables from earlier tuning scripts.
  sed -i '/^PRODUCT_DEXPREOPT_PROFILE_GUIDED_OPTIMIZATION/d; /^PRODUCT_DEXPREOPT_SPEED_APPS_FILTER/d' "${dmk}"
  if ! grep -q '^PRODUCT_DEXPREOPT_SPEED_APPS' "${dmk}"; then
    printf '\nPRODUCT_DEXPREOPT_SPEED_APPS += \\\n    SystemUI \\\n    Settings \\\n    Launcher3QuickStep \\\n    LatinIME \\\n    PackageInstaller\n' >> "${dmk}"
    echo "tune: dexpreopt speed-profile applied (5 apps)"
  fi
  if ! grep -q '^WITH_DEXPREOPT' "${dmk}"; then
    echo "WITH_DEXPREOPT := true" >> "${dmk}"
    echo "tune: dexpreopt enabled"
  fi
fi

# ============================================================
# 4. Clean up legacy no-op TARGET_GLOBAL_PROPERTY_OVERRIDES from BoardConfig.mk
# ============================================================
bcfg="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/BoardConfig.mk"
if [[ -f "${bcfg}" ]] && grep -q 'TARGET_GLOBAL_PROPERTY_OVERRIDES\|RADXOID_PERFORMANCE_TUNED' "${bcfg}"; then
  sed -i '/^TARGET_GLOBAL_PROPERTY_OVERRIDES /d; /^# RADXOID_PERFORMANCE_TUNED$/d' "${bcfg}"
  echo "tune: removed legacy no-op TARGET_GLOBAL_PROPERTY_OVERRIDES from BoardConfig.mk"
fi

echo "Performance tuning complete."
