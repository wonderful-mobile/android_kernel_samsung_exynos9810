# Exynos 9810 Wonderful Kernel — KVM (EL2) Research & Tweaks Roadmap

Handoff reference for continuing Exynos 9810 (`crownlte` Note 9, `star2lte` S9+, `starlte` S9) development in a new session, including **REA bootloader analysis for KVM/EL2** and **Wonderful Kernel + Wonderful Manager v2 parity tweaks**.

---

## 1. Current Repository Baseline

- **Kernel repo:** `/home/mind/Development/wonderful-kernel-exynos9810` (branch `wonderful`, HEAD `c8bcb29fd`, Linux `4.9.337`)
- **Manager repo:** `/home/mind/Development/wonderful-manager-v2` (branch `main`, `v2.2.0` — already detects `SocFamily.EXYNOS_9810`, `GpuBackend.EXYNOS_MALI`, and `VoltageBackend.EXYNOS_PERCENT`)
- **Pixel reference repo (for backport patterns):** `/home/mind/Development/wonderful-pixel-experiment` (branch `wonderful-17`)
- **Build scripts:** `build.sh` / `run.sh`, config fragment `wonderful/wonderful.config`, device configs in `arch/arm64/configs/{exynos9810,crownlte,star2lte,starlte}_defconfig`
- **Already integrated on Exynos 9810:**
  - KernelSU-Next (`v3.4.2`, UAPI 5 `EVENT_SERVICES`) + SUSFS (`legacy-susfs-v2`)
  - NoMount (`v2.3.1`, `--nomount`)
  - `/sys/power/percent_margin` undervolt interface (`dc6996e3b`) + `--undervolt` / `--experimental` build flags
  - ThinLTO default, BBR (with internal pacing) + `fq`/`fq_codel`, LZ4 (NEON) + ZSTD ZRAM, UFS/F2FS/SDFAT debug stripping, `CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`

---

## 2. Part 1 — Enabling KVM / EL2 on Exynos 9810

### Why KVM Doesn't Work Out of the Box
- Mainline ARM64 KVM (`arch/arm64/kvm`, `virt/kvm` — already in this 4.9.337 tree) expects the Linux kernel to boot at **EL2 (Hyp mode)** so `arch/arm64/kernel/head.S` (`el2_setup`) can install `__hyp_stub_vectors` in `VBAR_EL2`.
- Samsung's `sboot.bin` / EL3 monitor (`el3_mon`) drops the CPU to **EL1** before entering Linux because Samsung reserves EL2 for Knox **UH (μHypervisor) / RKP (Real-time Kernel Protection)**.

### Key In-Tree Discovery (`init/uh.c` & `init/_uh.S`)
Even with `CONFIG_UH` disabled, Samsung's kernel source already documents the EL3 SMC call that elevates EL1 → EL2:
- **`init/uh.c`:**
  - `UH_64BIT_SMC_CALL_MAGIC = 0xC2000400`
  - `uh_disable()` calls `_uh_goto_EL2(0xC2000400, virt_to_phys(&_uh_disable), 0x2000, 1 /* AArch64 */, NULL, 0)` — passing the physical address of an **unsigned** `.init.text` function directly to EL3!
  - `uh_entry()` passes `virt_to_phys(uei->text_head)` with `UH_START = 0xB0500000`, `UH_SIZE = 1 MiB` (`include/linux/uh.h`).
- **`init/_uh.S`:**
  - `_uh_goto_EL2` executes `smc #0; isb; ret`.
  - `_uh_disable` returns via `SMC_64BIT_RET_MAGIC = 0xC2000401`.

### REA Bootloader Analysis Checklist (Do This First!)
Before patching `head.S`, inspect the exact target device's Samsung **`BL_*.tar.md5`** firmware (extract `sboot.bin`, `el3_mon` / `mon.bin`, `ldfw.img`, `up_param`) using **REA** (`inspect_firmware_regions`, `search_bytes`, `search_instructions`, `open_binary`):

1. **Locate the `0xC2000400` / `0xC2000401` SMC handler in EL3 (`sboot.bin` / `el3_mon`):**
   - Confirm whether unsigned EL2 entry is still allowed on the exact One UI 2.5 bootloader binary revision (`U`/`S` bit).
   - Check every argument check on `x1` (entry PA), `x2` (stack offset), `x3` (AArch64 mode), `x4` (`UH_START`), `x5` (`UH_SIZE`):
     - Does EL3 require `x1` to fall inside `0xB0500000..0xB0600000` (`UH_START`), or is any DRAM physical address accepted?
     - Does EL3 check an RSA/SHA signature or magic header on `x4`/`x1`?
     - Is there a **one-shot lock flag** in EL3 SRAM that blocks `0xC2000400` after the first call?
2. **Trace `PSCI CPU_ON` (`0xC4000003`) & `CPU_SUSPEND` (`0xC4000001`) in EL3:**
   - Do secondary cores boot in EL1 (requiring the trampoline on every secondary core) or inherit EL2?
   - When a core exits deep idle (`C2` / `CPD` / `SICD`) or system suspend, does EL3 wipe `VBAR_EL2` / `HCR_EL2` / `SCTLR_EL2`, and can `0xC2000400` be called again on resume?
3. **Check `CNTFRQ_EL0` & GICv2/GICv3 initialization:**
   - Verify whether `sboot.bin` initializes `CNTFRQ_EL0` identically on both Mongoose M3 (`cpu4-7`) and Cortex-A55 (`cpu0-3`) cores (uninitialized `CNTFRQ_EL0` breaks KVM guest timers).
   - Verify GIC version (`gicv2` vs `gicv3`) and GICv2 virtual CPU interface (`GICH`/`GICV`) presence in Exynos 9810 DTS (`arch/arm64/boot/dts/exynos/exynos9810.dtsi`).

### Kernel Implementation Plan (Once REA Confirms EL2 Entry Rules)
1. **EL1 → EL2 Trampoline (`arch/arm64/kernel/head.S` & `arch/arm64/kernel/sleep.S`):**
   - On primary boot (`el2_setup`), secondary boot (`secondary_holding_pen`), and suspend/idle resume (`cpu_resume`), if `CurrentEL == EL1`, invoke `SMC 0xC2000400` (staging a tiny stub into `UH_START` if EL3 enforces the address window) to run `el2_setup` in EL2, install `__hyp_stub_vectors` in `VBAR_EL2`, configure `HCR_EL2` / `CNTHCTL_EL2`, and `eret` cleanly back to EL1.
   - Ensure `CONFIG_UH`, `CONFIG_UH_RKP`, `CONFIG_UH_RKP_8G`, and `CONFIG_TIMA` remain disabled.
   - Check CPU idle / `cpu_pm` notifiers (`drivers/cpuidle/cpuidle-exynos64.c` or `exynos-pm.c`) so deep C-states either preserve EL2 or re-init hyp vectors on wakeup (or temporarily disable deep cluster power-down while a KVM VM is active).
2. **KVM & VirtIO Config (`wonderful/wonderful.config`):**
   - `CONFIG_VIRTUALIZATION=y`, `CONFIG_KVM=y`
   - `CONFIG_VHOST=y`, `CONFIG_VHOST_NET=y`, `CONFIG_VHOST_VSOCK=y` (check 4.9 availability), `CONFIG_TUN=y`, `CONFIG_TAP=y` / `CONFIG_MACVTAP=y`
   - `CONFIG_VIRTIO=y`, `CONFIG_VIRTIO_NET=y`, `CONFIG_VIRTIO_BLK=y`, `CONFIG_VIRTIO_MMIO=y`, `CONFIG_VIRTIO_PCI=y`, `CONFIG_VIRTIO_CONSOLE=y`, `CONFIG_VIRTIO_BALLOON=y`
   - `CONFIG_TRANSPARENT_HUGEPAGE=y`, `CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y`, `CONFIG_HUGETLBFS=y`, `CONFIG_KSM=y`
3. **Heterogeneous big.LITTLE Handling (Exynos M3 + Cortex-A55):**
   - Exynos 9810 mixes Mongoose M3 (big, `cpu4-7`) and Cortex-A55 (little, `cpu0-3`) with different MIDR/cache line/ISA features.
   - Linux 4.9 ARM64 KVM assumes homogeneous vCPU execution — test whether KVM init rejects heterogeneous CPUs or requires pinning QEMU to a single cluster (`taskset -c 4-7` for M3 or `taskset -c 0-3` for A55), and check `kvm_target_cpu()` in `arch/arm64/kvm/guest.c` (Mongoose M3 MIDR may need a `KVM_ARM_TARGET_GENERIC_V8` fallback entry!).
4. **Hardware Validation Checklist:**
   - `dmesg | grep -iE 'hyp|kvm|el2'` confirms `HYP mode available` & `kvm [1]: Hyp mode initialized successfully`.
   - `/dev/kvm` exists and opens cleanly.
   - Boot a Linux ARM64 guest via `qemu-system-aarch64 -M virt -accel kvm -cpu host` pinned to `cpu4-7`, verify network (`vhost-net`), survive screen-off suspend/resume without panic.

---

## 3. Part 2 — Wonderful Kernel & Manager Tweaks for Exynos 9810

### A. Charging Controls (`drivers/battery_v2/sec_battery.c` + Manager v2)
Reference implementation from Pixel (`wonderful-pixel-experiment` commits `bce1c52be` and `4983c1288`):
- **Audit Samsung's existing sysfs nodes** in `drivers/battery_v2/sec_battery.c`:
  - `batt_slate_mode` (check whether `1` truly cuts battery charging while keeping USB input powering the system — i.e., hardware bypass — or stops USB input entirely!)
  - `store_mode` + `store_mode_max` / `store_mode_min` (Samsung's built-in charge stop level!)
  - `siop_level` (`0..100` charge throttling — note lines 298–318 in `sec_battery.c`)
- **Add clean Wonderful sysfs controls** (or expose under `/sys/class/power_supply/battery/`):
  - `bypass_charging` (`0/1`): keep USB input current active while voting `0 mA` charging current to the battery cell (true gaming bypass charging, zero battery heat!).
  - `charge_current_limit_ma` (`0` = stock, `500..3500` mA): cap `fast_charging_current` cleanly without breaking AFC/QC/PD negotiation.
  - `charge_voltage_limit_mv` (`0` = stock, `3900..4400` mV): cap float voltage on the charger IC (`max77705` on S9/Note 9) for battery longevity.
  - `charge_stop_level` (`50..100%`).

### B. Voltage Margins & Live FV/ECT Table Parity (`drivers/soc/samsung/cal-if/fvmap.c`)
- Port the `/sys/kernel/wonderful/volt_margin/*` and `/sys/kernel/wonderful/fv_tables/*` interface (see Pixel commit `0f86ae18e`) alongside existing `/sys/power/percent_margin`.
- Lets Wonderful Manager inspect live boot vs. SRAM voltages per OPP on `lit`, `big`, `g3d`, `mif`, `int`, `cam`, `disp`, `mfc` and apply precise `6.25 mV` microvolt steps.

### C. Memory, I/O, Networking & Containers (Droidspaces-OSS Parity)
- **Memory & VM:**
  - Raise `DEFAULT_MAX_MAP_COUNT` in `include/linux/mm.h` from `65530` to `262144` (for QEMU, containers, Wine/Box64).
  - Enable `CONFIG_TRANSPARENT_HUGEPAGE=y` (`MADVISE` default), `CONFIG_HUGETLBFS=y`, `CONFIG_KSM=y`.
  - Keep `CONFIG_ZRAM_LRU_WRITEBACK=y` and check `vm.page-cluster = 0` default for ZRAM.
- **Storage I/O:**
  - Currently `cfq` is default (8 ms queue idling on UFS 2.1 flash); consider making `deadline` (already built-in!) or `noop`/`maple`/`zen` default to cut UFS random I/O latency.
- **Networking:**
  - Add `CONFIG_DEFAULT_FQ=y` (matches `CONFIG_DEFAULT_BBR=y` already enabled in `wonderful.config`).
  - Backport `seccomp` cumulative ancestor allow-cache short-circuit if Linux 4.9 has seccomp cache (check `kernel/seccomp.c` — bitmap cache landed in 5.11, so optional backport if needed).
- **Droidspaces-OSS Container Support:**
  - Audit and enable missing container configs in `wonderful/wonderful.config`: `CONFIG_SYSVIPC=y`, `CONFIG_POSIX_MQUEUE=y`, `CONFIG_UTS_NS=y`, `CONFIG_IPC_NS=y`, `CONFIG_NET_NS=y`, `CONFIG_CFS_BANDWIDTH=y`, `CONFIG_CGROUP_NET_PRIO=y`, `CONFIG_VETH=y`, `CONFIG_BRIDGE=y`, `CONFIG_MACVLAN=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_DEVTMPFS=y`, and IPv4/IPv6 NAT/MASQUERADE netfilter rules.

### D. Wonderful Manager v2 (`wonderful-manager-v2`) Exynos 9810 Polish
Add Samsung/Exynos 9810 detection & controls in `HardwareProfile.kt` & `KernelRepository.kt`:
- **Samsung Battery Health:** read `/sys/class/power_supply/battery/battery_cycle` (cycle count) and `/sys/class/power_supply/battery/fg_asoc` (Samsung fuel-gauge State of Health % directly!) + `batt_full_capacity`.
- **Samsung Charger Controls:** detect `batt_slate_mode` / `store_mode` / custom `bypass_charging` & `charge_current_limit_ma` under `/sys/class/power_supply/battery/` when `google,charger` isn't present.
- **Exynos 9810 UFS Health:** verify `/sys/devices/platform/11120000.ufs` (or `*.ufs`) descriptor paths (`health_descriptor/life_time_estimation_a`, `eol_info`, `clkscale_enable`, `clkgate_enable`).
- **Exynos CPU Hotplug & C-State Toggles:** wire the already-detected `hw.hasExynosHotplug` (`/sys/power/cpuhotplug/enabled`) and `hw.hasExynosCstate` (`/sys/power/cstate_control`) switches in `ComputeScreen.kt`!
- **Exynos Mali GPU (`17500000.mali`):** verify `clock`, `min_clock`, `max_clock`, `dvfs_governor`, `utilization`, `highspeed_clock`, `highspeed_load` read/write cleanly on real hardware.

---

## 4. Suggested Prompt for Your New Chat Session

> Read `/home/mind/Development/wonderful-kernel-exynos9810/wonderful/KVM_AND_TWEAKS_RESEARCH.md`.
> First, let's inspect my Exynos 9810 bootloader firmware at `<path/to/BL_*.tar.md5 or sboot.bin>` using REA to see how the `0xC2000400` EL2 SMC handler works and whether KVM/EL2 can be unlocked safely. After that, let's implement KVM + the Wonderful Kernel & Wonderful Manager tweaks for Exynos 9810.
