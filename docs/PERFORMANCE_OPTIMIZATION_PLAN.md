# RADXOID (Radxa ROCK 3A / RK3568) — Comprehensive Performance Optimization Plan

> **Audit Basis**: Ground-truth static inspection of the `v1.0.26` build tree (`/run/media/lich/EdgeBKP/radxoid/source`, compiled `kernel/.config`, RK3568 DTS/DTSI, `out/target/product/rk356x_rock_3a_r/` build props, fstabs, init scripts, APKs, and vendor HALs) and the RADXOID repository scripts.
>
> **Status**: **PLAN ONLY — NOT YET EXECUTED.** All file paths, line numbers, symbols, and properties below were verified directly against the current source tree and build outputs.

---

## 1. Hardware Profile & Current Baseline (`v1.0.26`)

| Subsystem | Radxa ROCK 3A Hardware (RK3568) | Current `v1.0.26` State |
| :--- | :--- | :--- |
| **CPU** | 4× ARM Cortex-A55 @ 408–1992 MHz (ARMv8.2-A, LSE atomics, FP16, DotProd, Crypto CE) | 64-bit userspace built for legacy **`armv8-a`**; `Power::interactive()` **overwrites `schedutil` back to `interactive`** |
| **GPU** | ARM Mali-G52 2EE (Bifrost) @ 200–800 MHz (`fde60000.gpu`) | **5 Mali kernel debug/trace options enabled (`=y`)**; `init.rk356x.rc` chowns wrong path (`ff400000.gpu`) |
| **Memory** | 2 / 4 / 8 GB LPDDR4/4X, DMC @ 1560 MHz (`dmc_ondemand`) | ZRAM `lz4` @ 50% RAM active, `swappiness=100`, default `page-cluster=3`, 2 GB tablet Dalvik heap (`heapminfree=512k`), no explicit `lmkd` PSI tuning |
| **Storage (SD/eMMC)** | `sdmmc0` (`mmc0`, SDR104 @ 150 MHz), `sdhci` (`mmc2`, eMMC 8-bit @ 200 MHz) | `/data` F2FS mounted with **`dirsync` + `discard` + software fallback AES-256-XTS FBE**; eMMC DTS missing **`mmc-hs200-1_8v`/`hs400`**; kernel default scheduler is **`cfq`**; `init.tune_io.rc` ignores `mmcblk0` |
| **Display** | HDMI 2.0 (4K60) + optional MIPI DSI1 | **MIPI DSI1 (`800x480`) + polling I2C touchscreen (`irq_mode=0`) unconditionally enabled** in DTS; `debug.hwui.use_partial_updates=false` |
| **OS / Build** | Android 11 (`rk356x_rock_3a_r-userdebug`), Linux 4.19 (Clang) | `userdebug` overhead (`lockprof`, `Traceur`); **154 APKs installed** (`debloat.sh` ineffective due to deferred `inherit-product` + incremental `out/`); **~9 phantom HALs/daemons running** (`rild`, `radio`, `camera`, `sensors`, `cas`, etc.) |
| **Kernel Compiler** | Clang (AOSP 11) | `CONFIG_LTO_NONE=y` despite `CONFIG_ARCH_SUPPORTS_THINLTO=y`; `CONFIG_DEBUG_LIST=y` |

### Note on Legacy Docs (`OPTIMIZATIONS.md` / `NEXT_OPTIMIZATIONS.md`)
Previous optimization docs referenced several **non-existent / no-op AOSP Make variables and properties** (`TARGET_GLOBAL_PROPERTY_OVERRIDES`, `BOARD_ZRAM_COMPRESSION`, `BOARD_TCP_CONGESTION_CONTROL`, `BOARD_CPU_MAX_FREQ`, `ro.sys.sf.vsync`, `ro.iostat.scheduler`). Those were correctly purged by `scripts/tune-performance.sh`. Conversely, note that **`MIDR_CORTEX_A55` is already in `kpti_safe_list`** (`kernel/arch/arm64/kernel/cpufeature.c:898`), so KPTI (`CONFIG_UNMAP_KERNEL_AT_EL0=y`) is **already bypassed at runtime** on RK3568 with zero overhead.

---

## 2. Tier 1 — Critical Bugs & Bottlenecks Actively Hurting `v1.0.26` (Highest ROI)

These are verified bugs or severe misconfigurations in the current image that directly degrade frame rate, I/O latency, and responsiveness.

### 1.1 Fix Power HAL Overwriting `schedutil` Back to `interactive` + Wire Real Boosts
- **Evidence**:
  - `hardware/rockchip/power_aidl/Power.cpp:318-326`:
    ```cpp
    void Power::interactive() {
        ...
        sysfs_write(CPU_CLUST0_GOV_PATH, "interactive");
        sysfs_write(CPU_CLUST1_GOV_PATH, "interactive");
    }
    ```
  - `scripts/tune-performance.sh` sets `CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y` and patches `init.rk30board.rc` to write `schedutil`, **but every time Android enters `Mode::INTERACTIVE` (boot completion / screen wake), `Power.cpp` immediately overwrites `policy0/scaling_governor` back to `interactive`**.
  - Additionally, `Power::setBoost()` (`Power.cpp:174-189`) is an **empty switch** even though `isBoostSupported()` reports all 6 boosts as supported (`0x003F`).
- **Plan**:
  1. Patch `Power::interactive()` (and `Power::powerSave(false)`) in `hardware/rockchip/power_aidl/Power.cpp` to write `"schedutil"` instead of `"interactive"`.
  2. Implement lightweight transient boost in `Power::setBoost()` for `Boost::INTERACTION` and `Boost::DISPLAY_UPDATE_IMMINENT` (temporarily raise `policy0/scaling_min_freq` to e.g. `1416000` kHz or `1608000` kHz for `durationMs` via a timer thread, or use schedutil `up_rate_limit_us` / `down_rate_limit_us`), and wire `Mode::EXPENSIVE_RENDERING` to raise `fde60000.gpu/min_freq` to `600000000`–`800000000` Hz.
  3. Set `DEBUG_EN 0` in `Power.cpp:22` (currently `1`, spamming `ALOGI`/`ALOGD` on every sysfs read).
- **Expected Impact**: Restores `schedutil` (faster frequency ramp from scheduler utilization signals, lower frame-time jitter), eliminates UI touch/scroll stutter, and stops logcat spam.

### 1.2 Fix Broken GPU Devfreq Path in `init.rk356x.rc` (`ff400000.gpu` -> `fde60000.gpu`)
- **Evidence**:
  - `kernel/arch/arm64/boot/dts/rockchip/rk3568.dtsi:1237`: RK3568 Mali-G52 is **`gpu@fde60000`** (`/sys/class/devfreq/fde60000.gpu/`).
  - `device/rockchip/rk356x/init.rk356x.rc:2-8` runs `chown`/`chmod` on **`/sys/class/devfreq/ff400000.gpu/{governor,min_freq,max_freq}`** (a copy-paste bug from RK3399/RK3328) and writes `/sys/devices/system/cpu/cpufreq/policy0/interactive/target_loads 65` (which errors under `schedutil`).
- **Plan**:
  1. Change `ff400000.gpu` to `fde60000.gpu` in `device/rockchip/rk356x/init.rk356x.rc`.
  2. Remove the obsolete `interactive/target_loads` write and replace with `schedutil` rate-limit tuning:
     - `write /sys/devices/system/cpu/cpufreq/schedutil/up_rate_limit_us 500`
     - `write /sys/devices/system/cpu/cpufreq/schedutil/down_rate_limit_us 20000` (fast ramp-up in 0.5 ms, hold frequency for 20 ms to prevent clock oscillation during games/emulation).
- **Expected Impact**: Enables system-level GPU frequency scaling/profiling and eliminates CPU frequency drop-offs between rendered frames.

### 1.3 Fix `/data` F2FS Mount Bottlenecks (`dirsync`, Synchronous `discard`, and Software FBE Fallback)
- **Evidence**:
  - Generated `vendor/etc/fstab.rk30board` (from `device/rockchip/common/scripts/fstab_tools/fstab.in:26` + `device/rockchip/common/build/rockchip/RebuildFstab.mk:18`):
    ```
    /dev/block/by-name/userdata /data f2fs noatime,nosuid,nodev,dirsync,discard,reserve_root=32768,resgid=1065 latemount,wait,check,fileencryption=aes-256-xts:aes-256-cts:v2+inlinecrypt_optimized,...
    ```
  - **`dirsync`**: Forces every single directory metadata mutation (file create/rename/unlink, SQLite WAL/journal, shader cache write, APK install) to flush synchronously to flash. On microSD cards (50–300 random IOPS), this is the **#1 cause of UI freezes, slow app installs, and stuttering shader compilation**.
  - **`discard`**: Issues synchronous TRIM/erase commands inline on file deletion; cheap microSD cards frequently stall 100–500 ms per discard. F2FS already supports async discard (`discard_granularity`) or Android's idle `fstrim` via `vold`.
  - **`fileencryption=...inlinecrypt_optimized`**: Confirmed via `kernel/.config` (`CONFIG_BLK_INLINE_ENCRYPTION_FALLBACK=y`) that RK3568 has **no hardware inline crypto engine** on `dwmmc`/`sdhci`, so every read/write to `/data` goes through CPU software AES-256-XTS (`blk-crypto-fallback`). Even with ARM64 Crypto Extensions, this adds CPU + latency overhead on every page fault and ROM/shader read.
- **Plan**:
  1. **Always safe (Tier 1A)**: In `device/rockchip/common/build/rockchip/RebuildFstab.mk` (or `fstab.in`), set `sync_flags := none` (removing `,dirsync` — note GSI already uses `none` at line 16!) and replace `discard` with `nodiscard` (relying on Android's periodic idle `fstrim`) or verify F2FS `background_gc=on` + `inline_xattr,inline_data,inline_dentry`.
     - *Trade-off*: Slightly higher chance of losing an un-fsynced recent directory entry on sudden hard power-cut, though F2FS's `checkpoint=fs` + atomic checkpointing protects filesystem consistency.
  2. **Optional Gaming/SBC Profile (Tier 1B — explicit security trade-off)**: For a dedicated offline gaming/emulation SBC image where physical theft encryption is not required, evaluate switching FBE from `aes-256-xts:aes-256-cts` to `adiantum` (needs `CONFIG_CRYPTO_ADIANTUM=y`, faster only on CPUs *without* AES-CE — on Cortex-A55 *with* AES-CE, AES-256-XTS is actually faster than Adiantum!) OR removing `fileencryption=...` altogether on an opt-in `ROCK3A_NO_FBE=1` build flavor (requires clean `userdata` format on first boot).
- **Expected Impact**: Removing `dirsync` + synchronous `discard` yields **2×–5× faster random write / app install / shader cache / cold app launch** on microSD and eMMC; optional unencrypted `/data` adds another **15–35% sequential/random I/O throughput** and frees Cortex-A55 cycles during asset streaming.

### 1.4 Enable eMMC HS200 / HS400 in Rock 3A DTS
- **Evidence**:
  - `kernel/arch/arm64/boot/dts/rockchip/rk3568-radxa-3A.dtsi:884-891`:
    ```dts
    &sdhci {
        bus-width = <8>;
        supports-emmc;
        non-removable;
        rockchip,txclk-tapnum = <0x8>;
        max-frequency = <200000000>;
        status = "okay";
    };
    ```
  - Verified in `kernel/drivers/mmc/core/host.c:312-320` and `sdhci-of-dwcmshc.c:365-374`: `mmc_of_parse()` **only** enables `MMC_CAP2_HS200_1_8V_SDR` / `MMC_CAP2_HS400_1_8V` / `MMC_CAP2_HS400_ES` when the DTS node explicitly specifies `mmc-hs200-1_8v` / `mmc-hs400-1_8v` / `mmc-hs400-enhanced-strobe`! Without them, eMMC is capped at legacy 52 MHz High Speed (~45–50 MB/s).
- **Plan**:
  1. Add `mmc-hs200-1_8v;` to `&sdhci` in `rk3568-radxa-3A.dtsi` (or an override in `rk3568-rock-3a.dts`). Verify with `cat /sys/kernel/debug/mmc2/ios`.
  2. Test `mmc-hs400-1_8v;` + `mmc-hs400-enhanced-strobe;` + `full-pwr-cycle-in-suspend;` on actual Rock 3A eMMC module (validate zero CRC/tuning errors under `fio` stress test; keep `mmc-hs200-1_8v` as guaranteed safe baseline if any third-party eMMC module dislikes HS400 at `txclk-tapnum = <0x8>`).
- **Expected Impact**: **3×–5× eMMC read/write bandwidth** (~50 MB/s -> ~170 MB/s HS200 or ~260–300 MB/s HS400) for users booting from Radxa eMMC modules.

### 1.5 Strip Mali-G52 Kernel Debug & Trace Instrumentation
- **Evidence**:
  - Compiled `kernel/.config` currently enables **all 5** Mali Bifrost debugging/profiling flags:
    - `CONFIG_MALI_BIFROST_DEBUG=y`
    - `CONFIG_MALI_BIFROST_ENABLE_TRACE=y`
    - `CONFIG_MALI_BIFROST_FENCE_DEBUG=y`
    - `CONFIG_MALI_BIFROST_GATOR_SUPPORT=y`
    - `CONFIG_MALI_BIFROST_SYSTEM_TRACE=y`
- **Plan**:
  - In `kernel/configs/rockchip/rock_3a.config`, explicitly disable all five:
    ```kconfig
    # CONFIG_MALI_BIFROST_DEBUG is not set
    # CONFIG_MALI_BIFROST_ENABLE_TRACE is not set
    # CONFIG_MALI_BIFROST_FENCE_DEBUG is not set
    # CONFIG_MALI_BIFROST_GATOR_SUPPORT is not set
    # CONFIG_MALI_BIFROST_SYSTEM_TRACE is not set
    ```
- **Expected Impact**: Eliminates per-drawcall / per-job kernel assertions, spinlock debug checks, fence debug timers, and tracepoint overhead on the Mali-G52 driver — lower CPU overhead in `surfaceflinger` and Vulkan/GLES games.

### 1.6 Disable Unconditional Phantom MIPI DSI1 Second Display & Polling I2C Touchscreen
- **Evidence**:
  - `kernel/arch/arm64/boot/dts/rockchip/rk3568-rock-3a.dts:6` unconditionally includes `radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi`, which:
    - Overwrites root `compatible` to `"radxa,rock-3a", "rockchip,rk3566"` (wrong SoC fallback!).
    - Enables `&video_phy1`, `&dsi1`, `&dsi1_in_vp1`, and `dsi1_panel` (`800x480`), forcing VOP2 to run a **second active display pipeline** and causing `drmhwc2` / SurfaceFlinger to treat an HDMI-only board as dual-display.
    - Enables `focaltech@38` on `i2c3` with **`irq_mode = <0>; // 0 poll`** (active I2C polling!) and `rockpi-mcu@45`.
- **Plan**:
  - Remove `#include "radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi"` from `rk3568-rock-3a.dts` for the default HDMI image (or split into a separate optional DTB/overlay for users who actually own the RPi 7-inch DSI panel).
  - Also disable `CONFIG_TOUCHSCREEN_FTS`, `CONFIG_DRM_PANEL_RASPITS_TC358762`, `CONFIG_TOUCHSCREEN_ROCKPI_FT5406`, `CONFIG_ROCKPI_MCU` in `rock_3a.config` for the HDMI profile.
- **Expected Impact**: Cuts unnecessary VOP2/DDR scanout bandwidth, eliminates dual-display HWC composition overhead (unlocking cleaner single-display overlay planes), speeds up boot by avoiding I2C probe timeouts, and eliminates polling touchscreen wakeups.

### 1.7 Upgrade 64-bit Toolchain Target from `armv8-a` to `armv8-2a` (Cortex-A55)
- **Evidence**:
  - `device/rockchip/rk356x/BoardConfig.mk:7-16`:
    - `TARGET_ARCH_VARIANT := armv8-a` (64-bit) while `TARGET_2ND_ARCH_VARIANT := armv8-2a` (32-bit)!
    - `TARGET_CPU_VARIANT := cortex-a55` is already set, which supports ARMv8.2-A instructions (LSE atomics `cas`/`ldadd` replacing LL/SC loops in Bionic/ART/Skia/pthread mutexes, FP16, RDMA, and `dotprod` on RK3568).
- **Plan**:
  1. Change `TARGET_ARCH_VARIANT := armv8-2a` (or verify `armv8-2a-dotprod` support in AOSP 11 Soong `build/soong/cc/config/arm64_device.go` and verify `asimddp` in `/proc/cpuinfo` on RK3568 hardware before enabling `dotprod`).
  2. Note: This triggers a full C/C++ + ART rebuild of `system`/`vendor`, so schedule alongside Phase 2.
- **Expected Impact**: **5–12% faster native code, ART runtime, Skia software paths, mutex/atomic contention, and Bionic `memcpy`/math** across the entire 64-bit OS.

---

## 3. Tier 2 — Kernel, Scheduler, Storage I/O, Memory & Network Optimizations

### 2.1 Fix `init.tune_io.rc` (Cover microSD `mmcblk0` + `dm-4`) & Replace `cfq` I/O Scheduler
- **Evidence**:
  - `kernel/.config`: `CONFIG_DEFAULT_IOSCHED="cfq"` (rotational HDD scheduler!).
  - `vendor/etc/init/init.tune_io.rc`:
    - Only tunes `mmcblk2` (eMMC) and `dm-0..dm-3` — **completely ignores microSD (`mmcblk0`, per `aliases { mmc0 = &sdmmc0; }`) and `dm-4` (`system_ext`)**!
    - Re-enables `iostats 1` after boot and drops `read_ahead_kb` to `128`.
- **Plan**:
  1. In `rock_3a.config`, switch default I/O scheduler away from `cfq`:
     - Enable `CONFIG_DEFAULT_NOOP=y` or `CONFIG_DEFAULT_DEADLINE=y` (and verify whether MMC uses legacy request queue or `blk-mq`; if `blk-mq`, set `mq-deadline` or `bfq` — `bfq` excels on slow microSD cards to prevent background writes from starving foreground reads; `mq-deadline`/`none` excels on fast eMMC/NVMe).
     - Also disable `CONFIG_IOSCHED_CFQ` / `CONFIG_CFQ_GROUP_IOSCHED` if unused.
  2. Rewrite `init.tune_io.rc` (or add a vendor `init.radxoid.rc`) to tune **both** `mmcblk0` (microSD) and `mmcblk2` (eMMC), plus `dm-0` through `dm-4`:
     - During `late-fs` (boot): `read_ahead_kb 2048`, `nr_requests 256`, `iostats 0`, `add_random 0`.
     - On `sys.boot_completed=1`:
       - Keep `iostats 0` and `add_random 0` (saves per-I/O atomic accounting & entropy-pool lock overhead).
       - Set `read_ahead_kb 256` (or `512` for sequential ROM/media workloads; benchmark 128 vs 256 vs 512 on microSD) and `scheduler bfq` (for `mmcblk0`) / `mq-deadline` or `noop` (for `mmcblk2`).
- **Expected Impact**: Faster boot from microSD, smoother multitasking when apps write to SD while foreground apps read, and lower per-I/O CPU overhead.

### 2.2 Tighten CPUset Isolation for Quad-Core RK3568
- **Evidence**:
  - `device/rockchip/rk356x/init.rk356x.rc:17-21`:
    ```rc
    write /dev/cpuset/foreground/cpus 0-3
    write /dev/cpuset/foreground/boost/cpus 0-3
    write /dev/cpuset/background/cpus 0-2
    write /dev/cpuset/system-background/cpus 0-2
    write /dev/cpuset/top-app/cpus 0-3
    ```
  - Allowing `background` and `system-background` onto 3 of the 4 homogeneous Cortex-A55 cores (`0-2`) lets background dexopt, MediaProvider, or sync jobs steal cache and CPU time from foreground games/emulators.
- **Plan**:
  - Restrict `background/cpus` to `0` and `system-background/cpus` to `0-1`, while keeping `foreground`, `foreground/boost`, `top-app`, and `restricted` on `0-3` (and `audio-app` / `camera-daemon` if present on `0-3`).
- **Expected Impact**: Reserves cores 2–3 exclusively for foreground/top-app threads, cutting frame-time p99 spikes during background activity.

### 2.3 ZRAM & Linux VM Tuning
- **Evidence**:
  - Already active: `persist.sys.zram_enabled=1`, `zram0/comp_algorithm = lz4`, `zramsize=50%`, `vm/swappiness = 100`.
  - Missing: `vm/page-cluster` defaults to `3` (reads 8 contiguous pages = 32 KB on every swap fault — designed for spinning disks, wastes CPU decompressing 7 unwanted ZRAM pages on every fault!).
- **Plan**:
  - In `init.rk356x.rc` (`on init` / `on property:sys.boot_completed=1`):
    - `write /proc/sys/vm/page-cluster 0` (single-page ZRAM swap-in; standard Google Pixel/AOSP recommendation for ZRAM).
    - `write /proc/sys/vm/vfs_cache_pressure 60` (keep dentries/inodes cached longer — big win on microSD).
    - `write /proc/sys/vm/dirty_background_ratio 5` and `write /proc/sys/vm/dirty_ratio 20` (start background writeback earlier to avoid huge dirty-page flush stalls on slow microSD).
    - `write /proc/sys/vm/extra_free_kbytes 24300` (maintains an emergency free-page reserve so allocation bursts in games don't stall on direct reclaim).
    - Tune `vm/swappiness`: `100` is good for 2 GB boards; for 4 GB / 8 GB boards, `60` reduces unnecessary ZRAM churn while keeping ample headroom.
    - Verify `max_comp_streams` on `zram0` (in Linux 4.19, `zram` uses per-CPU streams automatically, so verify before writing).
- **Expected Impact**: Eliminates 8× ZRAM decompression amplification, reduces microSD writeback stalls, and improves cached filesystem metadata hits.

### 2.4 Enable Kernel Clang ThinLTO & Trim Kernel Debug Overhead
- **Evidence**:
  - `kernel/.config`: `CONFIG_LTO_NONE=y`, `CONFIG_ARCH_SUPPORTS_LTO_CLANG=y`, `CONFIG_ARCH_SUPPORTS_THINLTO=y`, `CONFIG_DEBUG_LIST=y`, `CONFIG_FTRACE=y`, `CONFIG_TRACING=y`, `CONFIG_UPROBES=y`.
  - Kernel is already built with Clang (`will build kernel with Clang`).
- **Plan**:
  1. Disable `CONFIG_DEBUG_LIST` (runtime validation on every `list_add`/`list_del` across scheduler, VFS, DRM, SLUB).
  2. Test enabling `CONFIG_LTO_CLANG=y` + `CONFIG_THINLTO=y` in `rock_3a.config` (verify AOSP 11's bundled `lld` links cleanly with `rockchip_defconfig`; ThinLTO adds only ~2–3 minutes to kernel link time).
  3. On production/release kernel config, optionally disable `CONFIG_UPROBES`, `CONFIG_TRACING_EVENTS_GPIO`, and `CONFIG_DEBUG_INFO` (smaller build artifacts, faster link; keep `CONFIG_FTRACE` only if using Perfetto/systrace).
- **Expected Impact**: **3–7% kernel-wide speedup** (VFS, scheduler, network, DRM/Mali) from ThinLTO + removal of `DEBUG_LIST`.

### 2.5 Network Latency: Compile TCP BBR + `fq` & Fix Wi-Fi Scan/Sleep Settings
- **Evidence**:
  - `kernel/.config`: `CONFIG_DEFAULT_TCP_CONG="cubic"`; **`CONFIG_TCP_CONG_BBR` and `CONFIG_NET_SCH_FQ` are NOT enabled**.
  - `vendor/build.prop`: `wifi.supplicant_scan_interval=15` (scans every 15 seconds!), `ro.wifi.sleep.power.down=true`, `persist.wifi.sleep.delay.ms=0`.
- **Plan**:
  1. Enable in `rock_3a.config`:
     ```kconfig
     CONFIG_TCP_CONG_BBR=y
     CONFIG_NET_SCH_FQ=y
     CONFIG_DEFAULT_BBR=y
     ```
  2. Set sysctls in `init.rk356x.rc`: `net.core.default_qdisc = fq`, `net.ipv4.tcp_congestion_control = bbr`.
  3. Override `wifi.supplicant_scan_interval=180` (3 minutes instead of 15 seconds) and `ro.wifi.sleep.power.down=false` (SBC is wall-powered).
- **Expected Impact**: Eliminates periodic 15-second Wi-Fi latency spikes during game streaming (Moonlight/Parsec/Steam Link) and improves throughput/jitter under lossy Wi-Fi.

### 2.6 Thermal / IPA Budget & Per-App Performance Boost (`package_performance.xml`)
- **Evidence**:
  - `kernel/arch/arm64/boot/dts/rockchip/rk3568.dtsi:377-405`: `soc_thermal` uses `power_allocator` (IPA) with **`sustainable-power = <905>` mW**, passive trip0 at 75 °C, target trip1 at 85 °C. On a passively/actively cooled SBC (unlike a thin tablet), a 905 mW sustainable power budget causes IPA to cap CPU+GPU frequencies conservatively as soon as SoC temp approaches 75 °C!
  - `device/rockchip/rk356x/package_performance.xml` only whitelists `com.antutu.ABenchMark` and CTS! Rockchip's framework triggers `Power::performanceBoost(true)` (max CPU, max GPU, DMC `"p"` performance mode) when a whitelisted package is in the foreground.
- **Plan**:
  1. Add an optional **Active/Heatsink Cooling DTS profile** raising `sustainable-power` from `905` to `2200`–`3000` mW (keeping safe `trip-point-1 = 85000` mC and `soc_crit = 115000` mC intact — never raise critical shutdown!).
  2. Populate `device/rockchip/rk356x/package_performance.xml` with popular emulators & game-streaming clients (`com.retroarch`, `com.retroarch.aarch64`, `org.ppsspp.ppsspp`, `org.ppsspp.ppssppgold`, `org.dolphinemu.dolphinemu`, `com.github.stenzek.duckstation`, `xyz.aethersx2.android`, `com.limelight` / Moonlight, etc.) so RK3568 automatically locks CPU/GPU/DMC to peak performance while gaming and scales down cleanly on the launcher.
  3. Tune `gpu@fde60000` DTS `upthreshold = <30>` (down from `<40>`) so Mali-G52 scales up earlier on 60 FPS loads.
- **Expected Impact**: Eliminates premature thermal/power throttling on heatsinked boards and guarantees zero clock-ramp micro-stutters in emulators/streaming apps.

---

## 4. Tier 3 — Android Runtime (ART), Graphics/UI, Memory & Real Debloat

### 3.1 Fix Broken `scripts/debloat.sh` & Remove 30+ Unused APKs + 9 Phantom Vendor HALs
- **Evidence**:
  - `out/target/product/rk356x_rock_3a_r/` still contains **154 APKs**, including `TeleService.apk` (8.6M), `Gallery2.apk` (5.4M), `PrintSpooler.apk` (1.1M), `LiveWallpapersPicker.apk` (2.8M), and `WallpaperPicker.apk` (332K) — **even though `rk356x_rock_3a_r.mk` explicitly ran `PRODUCT_PACKAGES := $(filter-out ...)` on them!**
  - **Root cause**: (1) AOSP's `$(call inherit-product, ...)` defers evaluation of inherited makefiles until *after* `rk356x_rock_3a_r.mk` finishes, so `$(filter-out ...)` runs before inherited packages are even added; (2) incremental builds without `make installclean` leave previously installed APKs in `out/target/product/rk356x_rock_3a_r/`.
  - **Phantom vendor services running in `vendor/etc/init/`**:
    - Cellular (no modem): `rild.rc` (with malformed multiline `rild.libargs=-d\n/dev/ttyUSB2` and `ro.boot.noril=false`!), `android.hardware.radio@1.2-radio-service.rc`, `android.hardware.radio.config@1.0-service.rc`, `usb_dongle.rc`.
    - Camera (unless attached): `android.hardware.camera.provider@2.4-service.rc`, `android.hardware.camera.provider@2.4-external-service.rc`, plus `rkaiq_3A_server` & `rkaiq_tool_server` (`device/rockchip/rk356x/device.mk:102-104`).
    - Sensors (no G-sensor): `android.hardware.sensors@1.0-service.rc`, `BOARD_GSENSOR_MXC6655XA_SUPPORT := true`, `BOARD_GRAVITY_SENSOR_SUPPORT := true`, `BOARD_SENSOR_ST := true`, `ro.audio.monitorOrientation=true`.
    - Broadcast TV / NFC / Factory bloat: `android.hardware.cas@1.2-service.rc`, `NfcNci.apk` (3.5M despite `BOARD_NFC_SUPPORT := false`!), `StressTest.apk` (5.2M), `DeviceTest.apk` (1.5M), `RKUpdateService.apk` (2.4M), `ManagedProvisioning.apk` (9.6M), `Telecom.apk` (7.9M), `TelephonyProvider.apk`, `SimAppDialog.apk`, `BlockedNumberProvider.apk`, `BuiltInPrintService.apk`, `Contacts.apk` (9.3M), `Calendar.apk` (2.1M), `DeskClock.apk` (5.7M), `Camera2.apk` (5.0M), `PhotoTable.apk`, `EasterEgg.apk` (4.3M), `QuickSearchBox.apk`.
    - Optional NPU (only disable in a gaming-only flavor if RKNN AI is unused): `init.rknn_server.rc`, `rockchip.hardware.neuralnetworks@1.0-service.rc`.
- **Plan**:
  1. Replace the ineffective `$(filter-out ...)` in `scripts/debloat.sh` with a proper AOSP 11 mechanism:
     - Either a lightweight `RadxoidDebloatOverrides` dummy `Android.bp` / `Android.mk` module using `LOCAL_OVERRIDES_PACKAGES` (AOSP's official way to suppress inherited packages from `system`/`product`/`system_ext` without editing upstream AOSP makefiles!), **plus** running `m installclean` when switching between standard and lean flavors.
  2. Disable nonexistent hardware flags in `rk356x_rock_3a_r/BoardConfig.mk` & `rk356x_rock_3a_r.mk`:
     - Set `ro.boot.noril=true`, `ro.radio.noril=true`, `ro.factory.without_battery=true`, `ro.audio.monitorOrientation=false`; fix/remove `rild.libpath` & `rild.libargs`.
     - Set `BOARD_GSENSOR_MXC6655XA_SUPPORT := false`, `BOARD_GRAVITY_SENSOR_SUPPORT := false`, `BOARD_SENSOR_ST := false`.
     - Make `BOARD_CAMERA_SUPPORT` / `BOARD_CAMERA_SUPPORT_EXT` / `rkaiq_*` configurable (off in `lean`, keep USB webcam support optional if needed).
- **Expected Impact**: Frees **~120–200 MB of RAM at idle**, shrinks `super.img` by ~100+ MB, eliminates ~15 background processes/binders, and shaves **3–6 seconds off boot time**.

### 3.2 Release Variant (`user` vs `userdebug`) & ART / Dexpreopt Tuning
- **Evidence**:
  - `system/build.prop`: `ro.build.type=userdebug`, `dalvik.vm.lockprof.threshold=500`, `persist.debug.dalvik.vm.core_platform_api_policy=just-warn`, `Traceur.apk` (7.5M) installed.
  - `rk356x_rock_3a_r.mk`: `WITH_DEXPREOPT := true`, 5 apps in `PRODUCT_DEXPREOPT_SPEED_APPS`, but `PRODUCT_SYSTEM_SERVER_COMPILER_FILTER` is not set to `speed`, and `pm.dexopt.*` uses stock defaults.
- **Plan**:
  1. Offer a `TARGET_BUILD_VARIANT=user` release flavor (keeping `userdebug` for bring-up/dev) once first-boot hardware verification passes — removes `dalvik.vm.lockprof.threshold=500`, `Traceur`, debug assertions, and verbose `userdebug` logging (can still enable ADB via Developer Options or `ro.adb.secure=0` in a custom dev-release flavor if desired).
  2. Set `PRODUCT_SYSTEM_SERVER_COMPILER_FILTER := speed` (full AOT compilation of `system_server` — noticeably faster ActivityManager, WindowManager, and InputDispatcher latency).
  3. Set `PRODUCT_DEX_PREOPT_DEFAULT_COMPILER_FILTER := speed-profile` (or `quicken` for non-critical apps to save space) and keep `PRODUCT_DEXPREOPT_SPEED_APPS` for `SystemUI`, `Settings`, `Launcher3QuickStep`, `LatinIME`, `PackageInstaller`, `DocumentsUI`, `PermissionController`.
  4. Tune `pm.dexopt.*` in `rk356x_rock_3a_r.mk`:
     - `pm.dexopt.first-boot=quicken` (fast first boot)
     - `pm.dexopt.install=speed-profile` (fast app installs, compiles hot paths via profile)
     - `pm.dexopt.bg-dexopt=speed` (compiles installed apps/emulators fully AOT while idle)
     - `dalvik.vm.dex2oat-threads=4`, `dalvik.vm.boot-dex2oat-threads=4` (already set — keep!).
  5. Keep `RockchipPinnerService` enabled (verified in `vendor/rockchip/common/apps/RockchipPinnerService/arm64/res/values/config.xml` — it pins `boot.oat`, `framework.jar`, `services.jar`, `libsurfaceflinger.so`, `librga.so` in RAM, preventing eviction). On 4 GB+ builds, uncomment `SystemUI.apk` / `SystemUI.odex` in its pin list.
- **Expected Impact**: Faster system responsiveness, lower input-to-display latency, faster app launches, and zero monitor-lock profiling overhead.

### 3.3 Dalvik Heap & LMKD (PSI) Tuning
- **Evidence**:
  - `rk356x_rock_3a_r.mk:23` inherits `frameworks/native/build/tablet-10in-xhdpi-2048-dalvik-heap.mk`:
    - `dalvik.vm.heapminfree=512k`, `dalvik.vm.heapmaxfree=8m`, `dalvik.vm.heapgrowthlimit=192m`, `dalvik.vm.heapsize=512m`.
  - **Zero `ro.lmk.*` properties** are configured in `system/build.prop` or `vendor/build.prop`.
- **Plan**:
  1. For 4 GB / 8 GB Rock 3A boards, switch to `phone-xhdpi-4096-dalvik-heap.mk` (or override `heapminfree=2m`, `heapmaxfree=16m`, `heapgrowthlimit=256m`, `heapsize=512m`) to cut GC frequency (keep 2048 heap if targeting 2 GB Rock 3A boards!).
  2. Configure Android 11 `lmkd` PSI properties in `rk356x_rock_3a_r.mk`:
     ```makefile
     PRODUCT_PROPERTY_OVERRIDES += \
         ro.lmk.use_psi=true \
         ro.lmk.psi_partial_stall_ms=70 \
         ro.lmk.psi_complete_stall_ms=700 \
         ro.lmk.kill_heaviest_task=true \
         ro.lmk.kill_timeout_ms=100 \
         ro.lmk.swap_free_low_percentage=10 \
         ro.lmk.thrashing_limit=100 \
         ro.lmk.thrashing_limit_decay=10
     ```
     *(Verify `CONFIG_PSI=y` in `kernel/.config` before enabling `ro.lmk.use_psi=true`; if absent in 4.19, enable `CONFIG_PSI=y` in `rock_3a.config` or fall back to vmpressure `ro.lmk.use_minfree_levels=true`.)*
- **Expected Impact**: Fewer GC pauses in Java/Kotlin UIs and proactive eviction of bloated background apps before thrashing kills emulator frame pacing.

### 3.4 Graphics, SurfaceFlinger, HWUI & Display Resolution
- **Evidence**:
  - `vendor/build.prop`:
    - `debug.hwui.use_partial_updates=false` (forces full-screen UI redraw every frame).
    - `vendor.hwc.compose_policy=1` (good — enables VOP2 hardware plane composition instead of GLES fallback).
    - `vendor.gralloc.disable_afbc=0` (good — AFBC enabled; verify active in `dumpsys SurfaceFlinger`).
    - `ro.hwui.use_vulkan=` (empty -> Skia OpenGL ES).
    - `ro.vendor.frameratelock=true`, `sf.power.control=2073600` (1080p pixel threshold).
- **Plan**:
  1. **Default HDMI resolution to 1080p60** (instead of 4K60 on 4K TVs) for gaming/UI: Mali-G52 2EE has limited fill-rate and memory bandwidth; 1080p60 gives **4× higher GPU headroom** than 4K60. Keep 4K selectable in HDMI Settings.
  2. **Benchmark `debug.hwui.use_partial_updates=true`** on hardware (verify zero visual glitches on Mali-G52 Bifrost; if clean, dramatically reduces GPU load for partial UI updates like cursors, scrollbars, and HUDs).
  3. **Benchmark Skia Vulkan (`ro.hwui.use_vulkan=true` / `debug.hwui.renderer=skiavk`) vs SkiaGL**: Only enable if Mali Bifrost driver shows faster frametimes and zero crashes in `Settings`/`Launcher3`/`WebView`.
  4. **Bake QOL animation scales into `defaults.xml`** (or `init.rk356x.rc` first-boot) so snappy `0.5×` (or `0×`) window/transition/animator scales are active out-of-the-box without needing `scripts/apply-device-qol.sh`.
  5. **Test SurfaceFlinger latency tuning**: `debug.sf.latch_unsignaled=1` (reduces frame-drop stalls by latching buffers that finish GPU work just before VSYNC) and evaluate `ro.surface_flinger.max_frame_buffer_acquired_buffers=3`.
  6. **Note on `/sdcard` FUSE overhead**: Android 11 uses FUSE (`external_storage.sdcardfs.enabled=0`), which adds ~20–40% overhead for random reads inside `/sdcard/`. Recommend keeping `fuse` enabled for AOSP 11 compatibility, while documenting that storing huge ROM sets on an external exFAT/ext4 USB drive or using SAF/direct app-private storage avoids extra FUSE hops where applicable.

---

## 5. Tier 4 — Boot Time Optimizations

| Target | Current Bottleneck | Optimization | Est. Boot Time Saved |
| :--- | :--- | :--- | :--- |
| **Kernel console** | `rk3568-android.dtsi:10`: `earlycon=... console=ttyFIQ0` at 1.5 Mbps prints hundreds of kernel messages synchronously | Add `loglevel=3 quiet` to bootargs for release builds (keep `ttyFIQ0` available for `dmesg`/serial rescue) | **1.5–3.5 s** |
| **DTS probing** | Unconditional `radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi` probes nonexistent DSI1 + I2C3 `focaltech`/`rockpi_mcu` | Remove from default HDMI DTS (Item 1.6) | **1–2 s** |
| **Storage boot boost** | `init.tune_io.rc` misses `mmcblk0` (microSD) and `dm-4` | Boost `mmcblk0` + `dm-0..dm-4` `read_ahead_kb=2048` & `nr_requests=256` during `late-fs` (Item 2.1) | **1–3 s** |
| **Phantom HALs & APKs** | Starting `rild`, `radio@1.2`, `camera`, `sensors`, `cas`, `NfcNci`, `RKUpdateService`, `StressTest`, `DeviceTest`, etc. | Strip phantom HALs & APKs via real debloat (Item 3.1) | **3–6 s** |
| **Boot animation & DEX** | Stock bootanimation + `first-boot` dexopt | Use lightweight/short bootanimation (or `debug.sf.nobootanimation=1` in ultra-fast profile) + `pm.dexopt.first-boot=quicken` + `WITH_DEXPREOPT=true` | **2–5 s** |

---

## 6. Phased Execution Roadmap

### Phase 1 — Safe, Zero-Regression Quick Wins (Kernel + Init + PowerHAL)
1. Patch `hardware/rockchip/power_aidl/Power.cpp` (`schedutil` in `interactive()`, `DEBUG_EN 0`, real `INTERACTION` / `EXPENSIVE_RENDERING` boost).
2. Fix `device/rockchip/rk356x/init.rk356x.rc` (`fde60000.gpu`, `schedutil` rate limits, `cpuset` `0`/`0-1` for background, `vm/page-cluster=0`, `vfs_cache_pressure=60`, `dirty_*_ratio`, BBR sysctls).
3. Fix `init.tune_io.rc` (add `mmcblk0` and `dm-4`, keep `iostats=0` & `add_random=0`, tune `read_ahead_kb`).
4. Disable the 5 `CONFIG_MALI_BIFROST_*DEBUG/TRACE*` flags + `CONFIG_DEBUG_LIST`; enable `CONFIG_TCP_CONG_BBR`, `CONFIG_NET_SCH_FQ`, `CONFIG_PSI`, and switch default I/O scheduler off `cfq`.
5. Remove `,dirsync` (and test `nodiscard`) on `/data` in `RebuildFstab.mk` / `fstab.in`.
6. Fix `ro.boot.noril=true`, `ro.radio.noril=true`, `ro.factory.without_battery=true`, `wifi.supplicant_scan_interval=180`, `ro.audio.monitorOrientation=false`, and populate `package_performance.xml` with emulators/streaming apps.

### Phase 2 — Hardware & Compiler Acceleration (DTS + Toolchain + Kernel LTO)
1. Remove `radxa-rock3a-raspberrypi-7inch-touchscreen.dtsi` from default HDMI `rk3568-rock-3a.dts` (keep as separate optional DTB).
2. Add `mmc-hs200-1_8v;` to `&sdhci` in `rk3568-radxa-3A.dtsi` (and benchmark `mmc-hs400-1_8v;` + `mmc-hs400-enhanced-strobe;` on hardware).
3. Upgrade `TARGET_ARCH_VARIANT := armv8-2a` in `device/rockchip/rk356x/BoardConfig.mk` (test `armv8-2a-dotprod` after verifying `/proc/cpuinfo`).
4. Enable `CONFIG_LTO_CLANG=y` + `CONFIG_THINLTO=y` in `rock_3a.config`.
5. Add `PRODUCT_SYSTEM_SERVER_COMPILER_FILTER := speed`, `lmkd` PSI properties, and 4 GB Dalvik heap profile (with 2 GB option).

### Phase 3 — True Lean Debloat, Release Variant & Aggressive Gaming Profile
1. Replace `scripts/debloat.sh`'s `$(filter-out)` with a real `LOCAL_OVERRIDES_PACKAGES` module + `m installclean`, and disable unused `sensors`/`camera`/`cas`/`rild` HALs.
2. Add `TARGET_BUILD_VARIANT=user` release build target (keeping `userdebug` for development).
3. Hardware-benchmark optional toggles before making default:
   - `debug.hwui.use_partial_updates=true`
   - `ro.hwui.use_vulkan=true` (SkiaVK vs SkiaGL)
   - `debug.sf.latch_unsignaled=1`
   - Heatsink thermal profile (`sustainable-power = 2200–3000` mW)
   - Opt-in `ROCK3A_NO_FBE=1` unencrypted `/data` gaming flavor (explicit security trade-off)
   - Quiet kernel bootargs (`loglevel=3 quiet`).

---

## 7. On-Device Verification & Benchmark Checklist

Run these checks over `adb` before and after each phase to verify every change took effect and measure real gains:

```bash
# 1. Verify CPU governor stays schedutil AFTER screen wake / interaction
adb shell cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor
adb shell cat /sys/devices/system/cpu/cpufreq/schedutil/up_rate_limit_us
adb shell cat /sys/devices/system/cpu/cpufreq/schedutil/down_rate_limit_us

# 2. Verify GPU devfreq permissions, governor, and frequencies
adb shell ls -l /sys/class/devfreq/fde60000.gpu/
adb shell cat /sys/class/devfreq/fde60000.gpu/governor
adb shell cat /sys/class/devfreq/fde60000.gpu/cur_freq

# 3. Verify eMMC / microSD bus mode (look for HS200/HS400 on mmc2, SDR104 on mmc0)
adb shell cat /sys/kernel/debug/mmc0/ios
adb shell cat /sys/kernel/debug/mmc2/ios

# 4. Verify /data mount options (no dirsync, no sync discard), I/O scheduler, and read_ahead_kb
adb shell mount | grep ' /data '
adb shell cat /sys/block/mmcblk0/queue/scheduler /sys/block/mmcblk0/queue/read_ahead_kb /sys/block/mmcblk0/queue/iostats
adb shell cat /sys/block/mmcblk2/queue/scheduler /sys/block/mmcblk2/queue/read_ahead_kb 2>/dev/null

# 5. Verify ZRAM, VM, CPUset, TCP BBR, and LMKD
adb shell cat /sys/block/zram0/comp_algorithm /proc/sys/vm/page-cluster /proc/sys/vm/swappiness
adb shell cat /dev/cpuset/background/cpus /dev/cpuset/system-background/cpus /dev/cpuset/top-app/cpus
adb shell cat /proc/sys/net/ipv4/tcp_congestion_control
adb shell getprop | grep -E 'ro\.lmk\.|ro\.boot\.noril|dalvik\.vm\.|hwui|hwc\.compose_policy|ro\.build\.type'

# 6. Verify single display (no phantom DSI1) and AFBC / HWC overlay usage
adb shell dumpsys SurfaceFlinger | grep -E 'Display|AFBC|HWC|GLES' | head -n 30

# 7. Measure boot time, RAM, and frame-pacing
adb shell getprop | grep ro.boottime
adb shell dumpsys meminfo | head -n 35
adb shell dumpsys gfxinfo com.android.launcher3 framestats | tail -n 30
```
