# Wonderful Kernel build tools (Exynos 9810)

For the Galaxy Note9 (crownlte), S9+ (star2lte) and S9 (starlte), on stock
One UI and One UI port ROMs. Based on duhansysl's DS-ACK kernel
(Linux 4.9.337, https://github.com/duhansysl/exynos9810-kernel).

Quick start, from the top of the kernel source:

```bash
./run.sh                                  # asks which phone and root manager, then builds
./run.sh --root ksun                      # Note9 with KernelSU-Next, no questions
./build.sh --device star2lte --root bakasu --susfs
./build.sh --help                         # every option
```

The flashable zip ends up in `dist/`, one per phone model (e.g.
`Wonderful-0.1-N960F-KernelSU-Next-<sha>.zip`). Flash it in TWRP. It only
replaces the kernel and the device tree image inside your current boot image,
so the ramdisk and any Magisk/root setup in it stay untouched.

## Tuning and testing options

```bash
./build.sh --root ksun --experimental            # default experimental set
./build.sh --root ksun --experimental=touch,gpu  # only some items
./build.sh --root ksun --experimental=relr       # items that are never default
./build.sh --root ksun --undervolt big=-12500,lit=-12500
```

- `--nomount` builds in NoMount v2.3.1 (mountless module overlay; use it with
  the NoMount metamodule). Prebuilt NoMount LKMs need 5.10+, so on 4.9 it has
  to be built in. See `patches/nomount/SOURCE`.
- `--experimental` items need testing on the phone: `touch`, `gpu`, `mif`,
  `boost` (Note9 device tree), `wifi`, `kswapd`, `inline`, and, only when named,
  `carveout` (frees ~26 MB, adds ramoops for last_kmsg) and `relr`.
  Test one or two at a time so a problem points at its cause.
- `--undervolt` values are microvolts per domain (`big lit mif g3d int`). Start
  small (-12500) and raise step by step; every chip is different. At runtime,
  `/sys/power/percent_margin/*_margin_percent` takes the same microvolt values.
- Compiler output is in `out/<device>-<region>/build.log`; `--quiet` hides
  warnings on screen. The build warns if an option from `wonderful.config`
  does not survive `olddefconfig`.

## Files

| Path | What it is |
|---|---|
| `../build.sh` | Build script: toolchain, root driver, patches, kernel, zip |
| `../run.sh` | Friendly front end, uses Nix automatically when available |
| `../shell.nix` | Build environment (works on NixOS and any distro with Nix) |
| `device.conf` | Supported phones, regions, defconfig fragments, root managers |
| `wonderful.config` | Wonderful's own kernel config changes, applied last |
| `patches/experimental/` | Opt-in tuning patches (`--experimental`) |
| `patches/nomount/` | NoMount v2.3.1 for 4.9 (`--nomount`) |
| `anykernel.sh` | AnyKernel3 install script (checks the model before flashing) |
| `patches/susfs/<kver>/` | SUSFS ported to this kernel |
| `patches/root/<root>/` | Hook changes a root manager needs (without SUSFS) |
| `patches/root/<root>-susfs/` | Hook changes a root manager needs with SUSFS |
| `patches/driver/<root>/` | Small fixes to the downloaded root driver for Linux 4.9 |

The tree keeps KernelSU-style manual hooks (exec, faccessat, stat, read,
input, setresuid, reboot) in `fs/`, `kernel/` and `drivers/input/`. They do
nothing unless a root driver is built in.

Root drivers are pinned in `build.sh` (`KSUN_REF`, `SUKISU_REF`,
`BAKASU_REF`). Everything from `patches/` and the driver itself is applied
only during the build and removed afterwards. If a build was killed, run
`./build.sh --cleanup`.

Each phone/region builds in its own directory (`out/crownlte-eur`, ...), so
switching phones does not force a full rebuild. Do not build in the source
tree itself (`make` without `O=`): that breaks out-of-tree builds until you
run `make mrproper`.

duhansysl's original `apollo.sh` is still in the tree but is not used by
these tools.
