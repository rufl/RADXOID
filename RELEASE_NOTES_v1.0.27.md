# RADXOID v1.0.27 — Radxa ROCK 3A (RK3568)

[English](#english) | [Português (PT-BR)](#português-pt-br)

---

## English

### Overview
`v1.0.27` (`rk356x_rock_3a_r_20261202.1710_gpt.zip`) is a major performance and bootability release for the **Radxa ROCK 3A** (Android 11, SD/eMMC boot), incorporating Phase 1 and Phase 2 optimizations from [docs/PERFORMANCE_OPTIMIZATION_PLAN.md](docs/PERFORMANCE_OPTIMIZATION_PLAN.md).

### What's New & Fixed
- **CPU & Power HAL**: Fixed `Power::interactive()` overwriting `schedutil` back to `interactive`; added `schedutil` rate-limit tuning (`up_rate_limit_us=500`, `down_rate_limit_us=20000`) and tightened `cpuset` isolation (`background` on core `0`, `system-background` on `0-1`).
- **GPU (Mali-G52)**: Fixed `init.rk356x.rc` devfreq permissions (`fde60000.gpu`), disabled all 5 Mali Bifrost kernel debug/trace flags, and removed the phantom MIPI DSI1 / polling I2C touchscreen from the default HDMI DTS.
- **Storage & F2FS**: Removed `,dirsync` and synchronous `discard` (`nodiscard`) on `/data`, enabled `mmc-hs200-1_8v` on eMMC (`&sdhci`), replaced `cfq` with `mq-deadline`, and extended `init.tune_io.rc` to `mmcblk0` (microSD) + `mmcblk2` + `dm-0..4`.
- **Kernel & Network**: Enabled Clang ThinLTO (`CONFIG_LTO_CLANG`, `CONFIG_THINLTO`), `CONFIG_PSI`, and TCP `BBR` + `fq`; disabled `CONFIG_DEBUG_INFO` and `CONFIG_DEBUG_LIST`; set `wifi.supplicant_scan_interval=180`.
- **Toolchain, ART & Memory**: Compiled 64-bit userspace for `armv8-2a` (Cortex-A55), set `PRODUCT_SYSTEM_SERVER_COMPILER_FILTER=speed`, configured `vm.page-cluster=0` + `lmkd` PSI, disabled nonexistent RIL/G-sensor services, and whitelisted popular emulators/streaming apps in `package_performance.xml`.

### Required Files
- `RADXOID-Installer.exe` (Windows) or `RADXOID-Installer-linux-x86_64` (Linux) or `RADXOID-Installer.pyw`
- `rk356x_rock_3a_r_20261202.1710_gpt.zip` (verified with `verify-gpt-image.py`)
- `SHA256SUMS-v1.0.27.txt`

*(You can also extract the `.img` from the zip and flash it directly with Rufus in DD Image mode, balenaEtcher, or `scripts/flash-rock3a.sh`.)*

---

## Português (PT-BR)

### Visão Geral
A versão `v1.0.27` (`rk356x_rock_3a_r_20261202.1710_gpt.zip`) traz um grande pacote de otimizações de desempenho e boot para a **Radxa ROCK 3A** (Android 11, boot via microSD/eMMC), aplicando as Fases 1 e 2 do plano [docs/PERFORMANCE_OPTIMIZATION_PLAN.md](docs/PERFORMANCE_OPTIMIZATION_PLAN.md).

### Novidades e Correções
- **CPU e Power HAL**: Corrigido o `Power::interactive()` que revertia o governor `schedutil` para `interactive`; ajustados os limites do `schedutil` (`up_rate_limit_us=500`, `down_rate_limit_us=20000`) e isolamento de `cpuset` (`background` no núcleo `0`, `system-background` em `0-1`).
- **GPU (Mali-G52)**: Corrigido o caminho de `devfreq` no `init.rk356x.rc` (`fde60000.gpu`), desativadas as 5 flags de debug/trace do Mali no kernel e removido o display MIPI DSI1 / touch I2C em polling do DTS padrão HDMI.
- **Armazenamento e F2FS**: Removidos `,dirsync` e `discard` síncrono (`nodiscard`) em `/data`, ativado `mmc-hs200-1_8v` no eMMC (`&sdhci`), substituído `cfq` por `mq-deadline` e estendido o `init.tune_io.rc` para `mmcblk0` (microSD) + `mmcblk2` + `dm-0..4`.
- **Kernel e Rede**: Ativados Clang ThinLTO (`CONFIG_LTO_CLANG`, `CONFIG_THINLTO`), `CONFIG_PSI` e TCP `BBR` + `fq`; desativados `CONFIG_DEBUG_INFO` e `CONFIG_DEBUG_LIST`; `wifi.supplicant_scan_interval=180`.
- **Toolchain, ART e Memória**: Userspace 64-bit compilado para `armv8-2a` (Cortex-A55), `PRODUCT_SYSTEM_SERVER_COMPILER_FILTER=speed`, `vm.page-cluster=0` + `lmkd` PSI, serviços inexistentes de RIL/G-sensor desativados e emuladores/apps de streaming adicionados ao `package_performance.xml`.

### Arquivos Necessários
- `RADXOID-Installer.exe` (Windows), `RADXOID-Installer-linux-x86_64` (Linux) ou `RADXOID-Installer.pyw`
- `rk356x_rock_3a_r_20261202.1710_gpt.zip` (validado com `verify-gpt-image.py`)
- `SHA256SUMS-v1.0.27.txt`

*(Também é possível extrair o `.img` do zip e gravar diretamente no cartão SD usando o Rufus em modo DD Image, balenaEtcher ou `scripts/flash-rock3a.sh`.)*
