#!/usr/bin/env bash
#
# Wonderful Kernel build script (Exynos 9810: Galaxy S9, S9+ and Note9).
#
#   ./build.sh                                # Note9, no root
#   ./build.sh --root ksun                    # with KernelSU-Next
#   ./build.sh --root bakasu --susfs          # with BakaSU and SUSFS
#   ./build.sh --device star2lte --root ksun  # S9+ instead of the Note9
#
# Run "./build.sh --help" for every option. New to this? Use ./run.sh, which
# asks a few questions and calls this script for you.
#
# Root drivers and SUSFS are added only for the duration of the build: the
# script applies them to the source tree, builds, and removes them again, so
# the git tree stays clean.

set -Eeuo pipefail

SRC="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
cd "$SRC"
ORIG_ARGS=("$@")

# shellcheck source=wonderful/device.conf
. wonderful/device.conf

# ---------------------------------------------------------------- settings --

CLANG_NAME="clang-r522817" # Android clang 18.0.1, same as DS-ACK's default
CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/llvm-r522817/${CLANG_NAME}.tar.gz"
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-$HOME/.cache/wonderful/toolchains}"

AK3_REPO="https://github.com/osm0sis/AnyKernel3"
AK3_REF="${AK3_REF:-41f04bdb4ee30a44e429c2c1131d5e8bb32b15f1}"

# Root drivers, pinned to reviewed commits. Override with e.g. KSUN_REF=legacy.
KSUN_REPO="https://github.com/KernelSU-Next/KernelSU-Next"
KSUN_REF="${KSUN_REF:-b933b1f728116a456fbebf27b6a8772a640cdf23}" # legacy, v3.4.2 (same as DS-ACK)
BAKASU_REPO="https://github.com/Baka-SU/BakaSU"
BAKASU_REF="${BAKASU_REF:-5a0e8dd6cbfe62690d8060a3c3e98d35fe686eac}" # v1.0.0 (UAPI 7), SUSFS built in
SUKISU_REPO="https://github.com/SukiSU-Nova/SukiSU-Nova"
SUKISU_REF="${SUKISU_REF:-4bec532dd447e2852aa8932afa768255350c103a}" # builtin, v3.0.0
# SUSFS-enabled KernelSU-Next driver, used with --susfs. SukiSU and BakaSU
# have SUSFS built in.
KSUN_SUSFS_REPO="https://github.com/sidex15/KernelSU-Next"
KSUN_SUSFS_REF="${KSUN_SUSFS_REF:-d999a2aff11575c6e2f520129ecffb7c6058fb02}" # legacy-susfs-v2

SUSFS_CONFIGS="KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT
KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP"

DIST="$SRC/dist"
WORK="$SRC/.wonderful" # git-ignored cache for drivers and AnyKernel3

ROOT="none"
SUSFS=false
PERMISSIVE=false
UNDERVOLT=""
EXPERIMENTAL=""
# Experimental tuning, chosen with --experimental[=LIST]. "default" picks
# the set below; carveout and relr change the memory map / boot code and
# are only used when named.
EXP_DEFAULT="touch gpu mif boost wifi kswapd inline"
EXP_ALL="$EXP_DEFAULT carveout relr"
QUIET=false
NOMOUNT=false
LTO="${LTO:-default}"
JOBS="$(nproc)"
CLEAN=false
PACKAGE=true
CLEANUP_ONLY=false

# ----------------------------------------------------------------- helpers --

if [ -t 1 ]; then
	C_INFO=$'\e[1;34m' C_OK=$'\e[1;32m' C_ERR=$'\e[1;31m' C_OFF=$'\e[0m'
else
	C_INFO="" C_OK="" C_ERR="" C_OFF=""
fi
info() { echo "${C_INFO}==>${C_OFF} $*"; }
ok() { echo "${C_OK}==>${C_OFF} $*"; }
die() { echo "${C_ERR}error:${C_OFF} $*" >&2; exit 1; }

usage() {
	cat <<EOF
Wonderful Kernel build script for the $PLATFORM_NAME

Usage: ./build.sh [options]

  -d, --device NAME   phone to build for (default: $DEVICE):
                        crownlte  Galaxy Note9
                        star2lte  Galaxy S9+
                        starlte   Galaxy S9
      --region NAME   eur (F models, default) or kor (N models)
  -r, --root NAME     root manager built into the kernel:
                        none    no root (default)
                        ksun    KernelSU-Next
                        sukisu  SukiSU
                        bakasu  BakaSU
  -s, --susfs         add SUSFS (only with: $SUSFS_SUPPORTED)
      --permissive    SELinux always permissive (only if your ROM needs it)
      --undervolt LIST
                      boot-time voltage margins in microvolts, e.g.
                      big=-25000,lit=-12500 (domains: big lit mif g3d int).
                      Every chip is different: test small steps first.
      --experimental[=LIST]
                      tuning that needs on-device testing, all or by name:
                        touch    shorter touch boost (Note9 DTS)
                        gpu      lower CPU/memory floors at mid GPU clocks
                        mif      memory bus floor one step lower for big
                        boost    gentler LITTLE frequency ramp-up boost
                        wifi     no per-packet Wi-Fi logging
                        kswapd   kswapd on LITTLE cores only
                        inline   more cross-file inlining with ThinLTO
                        carveout free ~26 MB debug memory, add ramoops (*)
                        relr     RELR relocation packing, ~4 MB smaller (*)
                      (*) only when named, e.g. --experimental=relr,carveout
      --nomount       add NoMount v2.3.1 (mountless module overlay, works with
                      the NoMount metamodule's "nm" tool)
      --quiet         hide compiler warnings (they are kept in the build log)
  -j, --jobs N        parallel jobs (default: $(nproc))
      --lto MODE      default (ThinLTO, same as DS-ACK), thin or full
      --clean         delete the build directory before building
      --no-zip        build the kernel only, skip the flashable zip
      --cleanup       only remove a root driver left by an interrupted build
  -h, --help          show this help

The flashable zip is written to dist/.

Environment overrides: KSUN_REF, SUKISU_REF, BAKASU_REF, AK3_REF,
TOOLCHAIN_DIR, KBUILD_BUILD_USER, KBUILD_BUILD_HOST.
EOF
}

has_word() { [[ " $1 " == *" $2 "* ]]; }

# --------------------------------------------------------------- arguments --

while [ $# -gt 0 ]; do
	case "$1" in
	-d | --device) DEVICE="${2:-}"; shift 2 ;;
	--device=*) DEVICE="${1#*=}"; shift ;;
	--region) REGION="${2:-}"; shift 2 ;;
	--region=*) REGION="${1#*=}"; shift ;;
	-r | --root) ROOT="${2:-}"; shift 2 ;;
	--root=*) ROOT="${1#*=}"; shift ;;
	-s | --susfs) SUSFS=true; shift ;;
	--permissive) PERMISSIVE=true; shift ;;
	--undervolt) UNDERVOLT="${2:-}"; shift 2 ;;
	--undervolt=*) UNDERVOLT="${1#*=}"; shift ;;
	--experimental) EXPERIMENTAL="$EXP_DEFAULT"; shift ;;
	--experimental=*) EXPERIMENTAL="${1#*=}"; EXPERIMENTAL="${EXPERIMENTAL//,/ }"; shift ;;
	--quiet) QUIET=true; shift ;;
	--nomount) NOMOUNT=true; shift ;;
	-j | --jobs) JOBS="${2:-}"; shift 2 ;;
	--lto) LTO="${2:-}"; shift 2 ;;
	--clean) CLEAN=true; shift ;;
	--no-zip) PACKAGE=false; shift ;;
	--cleanup) CLEANUP_ONLY=true; shift ;;
	-h | --help) usage; exit 0 ;;
	*) usage; die "unknown option: $1" ;;
	esac
done

has_word "$DEVICES" "$DEVICE" || die "unknown device '$DEVICE' (choose: $DEVICES)"
has_word "$REGIONS" "$REGION" || die "unknown region '$REGION' (choose: $REGIONS)"
has_word "$ROOT_SUPPORTED" "$ROOT" || die "unknown root manager '$ROOT' (choose: $ROOT_SUPPORTED)"
if $SUSFS && ! has_word "$SUSFS_SUPPORTED" "$ROOT"; then
	die "SUSFS needs one of these root managers: $SUSFS_SUPPORTED"
fi
[[ "$JOBS" =~ ^[0-9]+$ ]] || die "--jobs needs a number"
has_word "default thin full" "$LTO" || die "--lto must be default, thin or full"
UV_CMDLINE=""
if [ -n "$UNDERVOLT" ]; then
	for kv in ${UNDERVOLT//,/ }; do
		[[ "$kv" =~ ^(big|lit|mif|g3d|int)=(-?[0-9]+)$ ]] ||
			die "--undervolt: '$kv' is not DOMAIN=MICROVOLTS (domains: big lit mif g3d int)"
		v="${BASH_REMATCH[2]}"
		((v >= -100000 && v <= 50000)) || die "--undervolt: $kv is outside -100000..50000 uV"
		UV_CMDLINE+=" $kv"
	done
fi

DEVICE_NAME="$(device_name "$DEVICE")"
MODEL="$(device_model "$DEVICE" "$REGION")"
OUT="$SRC/out/$DEVICE-$REGION"

case "$ROOT" in
none) VARIANT="Vanilla" ;;
ksun) VARIANT="KernelSU-Next" ;;
sukisu) VARIANT="SukiSU" ;;
bakasu) VARIANT="BakaSU" ;;
esac
$SUSFS && VARIANT="$VARIANT-SUSFS"
$PERMISSIVE && VARIANT="$VARIANT-Permissive"
for k in $EXPERIMENTAL; do has_word "$EXP_ALL" "$k" || die "--experimental: unknown item '$k' (choose: $EXP_ALL)"; done
$NOMOUNT && VARIANT="$VARIANT-NoMount"
[ -n "$EXPERIMENTAL" ] && VARIANT="$VARIANT-Exp"
[ -n "$UV_CMDLINE" ] && VARIANT="$VARIANT-UV"

# ------------------------------------------------------------- environment --

# On NixOS, re-run inside the FHS environment from shell.nix so Android's
# prebuilt clang works.
if ! $CLEANUP_ONLY && [ -z "${WONDERFUL_FHS:-}" ] && [ -e /etc/NIXOS ]; then
	if [ -n "${WONDERFUL_FHS_CMD:-}" ]; then
		exec "$WONDERFUL_FHS_CMD" -c "$(printf '%q ' "$SRC/build.sh" "${ORIG_ARGS[@]}")"
	fi
	die "on NixOS, run this from the Nix shell: nix-shell --run './build.sh ...'"
fi

$CLEANUP_ONLY || for tool in bc bison flex make perl python3 git curl zip cpio; do
	command -v "$tool" >/dev/null || die "missing '$tool'. Install the build dependencies (see README) or use nix-shell."
done

fetch_toolchain() {
	local dir="$TOOLCHAIN_DIR/$CLANG_NAME"
	if [ ! -x "$dir/bin/clang" ]; then
		info "Downloading Android clang ($CLANG_NAME, about 1.5 GB once)"
		rm -rf "$dir.tmp" && mkdir -p "$dir.tmp"
		curl -fL --retry 3 "$CLANG_URL" | tar -xz -C "$dir.tmp"
		rm -rf "$dir" && mv "$dir.tmp" "$dir"
	fi
	export PATH="$dir/bin:$PATH"

	# Samsung's FIPS integrity scripts (scripts/crypto, scripts/fmp) run
	# "${CROSS_COMPILE}readelf" and parse GNU readelf's output. The host's
	# GNU readelf reads arm64 files fine, so point the prefixed name at it.
	local shim="$WORK/bin" readelf
	readelf="$(command -v readelf)" || die "missing 'readelf' (GNU binutils)"
	mkdir -p "$shim"
	ln -sfn "$readelf" "$shim/aarch64-linux-gnu-readelf"
	export PATH="$PATH:$shim"
}

# Clone (or update) a git repo into the cache and check out a pinned ref.
# A full (blobless) clone is used because the root drivers compute their
# version number from the commit count.
fetch_repo() { # fetch_repo <url> <ref> <dir>
	local url="$1" ref="$2" dir="$3"
	if [ ! -d "$dir/.git" ]; then
		git clone --quiet --filter=blob:none "$url" "$dir"
	fi
	# Drop fixes applied by an earlier build (see patches/driver/).
	git -C "$dir" reset --quiet --hard
	git -C "$dir" clean --quiet -fd
	if ! git -C "$dir" checkout --quiet --detach "$ref" 2>/dev/null; then
		git -C "$dir" fetch --quiet --tags origin
		git -C "$dir" checkout --quiet --detach "$ref" ||
			git -C "$dir" checkout --quiet --detach "origin/$ref"
	fi
}

# ------------------------------------------------- temporary tree changes --

APPLIED_PATCHES=()
DRIVER_LINKED=false
DRIVER_REF=""

restore_tree() {
	local i
	for ((i = ${#APPLIED_PATCHES[@]} - 1; i >= 0; i--)); do
		git apply -R "${APPLIED_PATCHES[i]}" || echo "warning: could not revert ${APPLIED_PATCHES[i]}" >&2
	done
	APPLIED_PATCHES=()
	if $DRIVER_LINKED || [ -L drivers/kernelsu ]; then
		rm -f drivers/kernelsu
		sed -i '/^obj-\$(CONFIG_KSU) += kernelsu\/$/d' drivers/Makefile
		sed -i '/^source "drivers\/kernelsu\/Kconfig"$/d' drivers/Kconfig
		DRIVER_LINKED=false
	fi
}
trap restore_tree EXIT
# Ctrl+C or a kill should clean up too.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

apply_patch_dir() { # apply_patch_dir <dir>
	local p
	[ -d "$1" ] || return 0
	for p in "$1"/*.patch; do
		[ -e "$p" ] || continue
		info "Applying ${p#"$SRC"/}"
		git apply --check "$p" 2>/dev/null ||
			die "${p#"$SRC"/} does not apply cleanly. See the failed files with: git apply --check -v ${p#"$SRC"/}"
		git apply "$p"
		APPLIED_PATCHES+=("$p")
	done
}

setup_root() {
	local url ref drv="$ROOT"
	case "$ROOT" in
	none) return 0 ;;
	ksun) url="$KSUN_REPO" ref="$KSUN_REF" ;;
	sukisu) url="$SUKISU_REPO" ref="$SUKISU_REF" ;;
	bakasu) url="$BAKASU_REPO" ref="$BAKASU_REF" ;;
	esac
	# KernelSU-Next needs a separate SUSFS-enabled driver.
	if $SUSFS; then
		case "$ROOT" in
		ksun) url="$KSUN_SUSFS_REPO" ref="$KSUN_SUSFS_REF" drv="ksun-susfs" ;;
		esac
	fi
	DRIVER_REF="$url@$ref"

	# Report v3.4.2 (UAPI 5) so the released KernelSU-Next v3.4.2 manager app
	# accepts the kernel without showing "Kernel update required".
	if [ "$drv" = ksun ] && [ "$ref" = b933b1f728116a456fbebf27b6a8772a640cdf23 ]; then
		export KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.2
	elif [ "$drv" = ksun-susfs ] && [ "$ref" = d999a2aff11575c6e2f520129ecffb7c6058fb02 ]; then
		export KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.2-susfs
	fi

	info "Fetching $VARIANT driver ($drv @ ${ref:0:12})"
	fetch_repo "$url" "$ref" "$WORK/root/$drv"

	# Small fixes to the driver itself, e.g. for building on Linux 4.9.
	local p
	for p in "$SRC/wonderful/patches/driver/$drv"/*.patch; do
		[ -e "$p" ] || continue
		info "Applying ${p#"$SRC"/} to the driver"
		git -C "$WORK/root/$drv" apply "$p" || die "${p#"$SRC"/} does not apply to $drv @ ${ref:0:12}"
	done

	ln -sfn "../.wonderful/root/$drv/kernel" drivers/kernelsu
	printf 'obj-$(CONFIG_KSU) += kernelsu/\n' >>drivers/Makefile
	printf 'source "drivers/kernelsu/Kconfig"\n' >>drivers/Kconfig
	DRIVER_LINKED=true

	local kver
	kver="$(make -s kernelversion | cut -d. -f1-2)"
	if $SUSFS; then
		apply_patch_dir "$SRC/wonderful/patches/susfs/$kver"
		apply_patch_dir "$SRC/wonderful/patches/root/$ROOT-susfs"
	else
		apply_patch_dir "$SRC/wonderful/patches/root/$ROOT"
	fi
}

setup_nomount() {
	$NOMOUNT || return 0
	apply_patch_dir "$SRC/wonderful/patches/nomount"
}

setup_experimental() {
	local k p
	for k in $EXPERIMENTAL; do
		for p in "$SRC"/wonderful/patches/experimental/[0-9]*-"$k".patch; do
			[ -e "$p" ] || continue
			info "Applying ${p#"$SRC"/}"
			git apply --check "$p" 2>/dev/null || die "${p#"$SRC"/} does not apply cleanly"
			git apply "$p"
			APPLIED_PATCHES+=("$p")
		done
	done
	has_word "$EXPERIMENTAL" inline && MAKE_ARGS+=(LTO_IMPORT_INSTR_LIMIT=30)
	if [ "$DEVICE-$REGION" != crownlte-eur ]; then
		for k in touch gpu mif boost carveout; do
			has_word "$EXPERIMENTAL" "$k" &&
				echo "${C_ERR}warning:${C_OFF} --experimental=$k only changes the Note9 (N960F) device tree so far" >&2
		done
	fi
	return 0
}

# ------------------------------------------------------------------- build --

MAKE_ARGS=(
	-C "$SRC" O="$OUT" ARCH=arm64
	LLVM=1 LLVM_IAS=1
	# Set explicitly: this Makefile detects the linker type before LLVM=1
	# switches LD to ld.lld, and then refuses LTO with GNU ld.
	CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm OBJCOPY=llvm-objcopy
	OBJDUMP=llvm-objdump READELF=llvm-readelf STRIP=llvm-strip
	CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi-
	CLANG_TRIPLE=aarch64-linux-gnu-
	LOCALVERSION="-wonderful-$PROJECT_VERSION-$VARIANT"
)
# Inside the Nix FHS shell, host tools are built with gcc (Android clang
# cannot find the host C runtime there). The kernel itself still uses clang.
[ -n "${WONDERFUL_FHS:-}" ] && MAKE_ARGS+=(HOSTCC=gcc HOSTCXX=g++)

kconfig() { "$SRC/scripts/config" --file "$OUT/.config" "$@"; }

# Warn about options from our fragments that olddefconfig silently dropped
# (missing dependency, typo, or the symbol does not exist in this tree).
check_config_fragment() { # check_config_fragment <file>
	local line sym want got
	while IFS= read -r line; do
		if [[ "$line" =~ ^CONFIG_([A-Za-z0-9_]+)=(.*)$ ]]; then
			sym="${BASH_REMATCH[1]}" want="${BASH_REMATCH[2]}"
		elif [[ "$line" =~ ^#\ CONFIG_([A-Za-z0-9_]+)\ is\ not\ set$ ]]; then
			sym="${BASH_REMATCH[1]}" want="n"
		else
			continue
		fi
		got="$(sed -n "s/^CONFIG_$sym=//p" "$OUT/.config")"
		[ -z "$got" ] && got="n"
		[ "$got" = "$want" ] || echo "${C_ERR}warning:${C_OFF} $1: CONFIG_$sym=$want did not stick (now: $got)" >&2
	done <"$1"
}

configure() {
	local f
	info "Configuring for the $DEVICE_NAME ($MODEL)"
	mkdir -p "$OUT"
	: >"$OUT/.config"
	while read -r f; do
		[ -f "$f" ] || die "missing config fragment: $f"
		cat "$f" >>"$OUT/.config"
		echo >>"$OUT/.config"
	done < <(defconfig_fragments "$DEVICE" "$REGION")

	$PERMISSIVE && kconfig --enable ALWAYS_PERMISSIVE
	if [ -n "$UV_CMDLINE" ]; then
		local cmdline
		cmdline="$(sed -n 's/^CONFIG_CMDLINE="\(.*\)"$/\1/p' "$OUT/.config")"
		kconfig --set-str CMDLINE "$cmdline$UV_CMDLINE"
	fi
	has_word "$EXPERIMENTAL" kswapd && echo "CONFIG_KSWAPD_CPU=0x0F" >>"$OUT/.config"
	$NOMOUNT && kconfig --enable NOMOUNT

	case "$ROOT" in
	none) kconfig --disable KSU ;;
	ksun) kconfig --enable KSU --enable KSU_MANUAL_HOOK ;;
	sukisu) kconfig --enable KSU --disable KPM ;;
	bakasu)
		# BakaSU picks its hook method in a choice: manual, or SUSFS inline hooks.
		if $SUSFS; then
			kconfig --enable KSU --disable KSU_MANUAL_HOOK --disable KSU_TRACEPOINT_HOOK --enable KSU_SUSFS
		else
			kconfig --enable KSU --disable KSU_TRACEPOINT_HOOK --enable KSU_MANUAL_HOOK
		fi
		;;
	esac

	local c
	if $SUSFS; then
		for c in $SUSFS_CONFIGS; do kconfig --enable "$c"; done
		# SUSFS v2 leaves unmounting to the root driver itself.
		kconfig --disable KSU_SUSFS_TRY_UMOUNT
		# Quiet by default; SUSFS logs every hidden path and mount.
		kconfig --disable KSU_SUSFS_ENABLE_LOG
	elif [ "$ROOT" = sukisu ]; then
		kconfig --disable KSU_SUSFS
	fi

	case "$LTO" in
	thin) kconfig --disable LTO_NONE --enable LTO_CLANG --enable THINLTO ;;
	full) kconfig --disable LTO_NONE --enable LTO_CLANG --disable THINLTO ;;
	esac

	make "${MAKE_ARGS[@]}" olddefconfig >/dev/null
	check_config_fragment wonderful/wonderful.config

	# Fail early if a requested option did not survive olddefconfig.
	if [ "$ROOT" != none ]; then
		grep -q '^CONFIG_KSU=y' "$OUT/.config" || die "CONFIG_KSU could not be enabled"
	fi
	if $SUSFS; then
		grep -q '^CONFIG_KSU_SUSFS=y' "$OUT/.config" || die "CONFIG_KSU_SUSFS could not be enabled"
	fi
	if $NOMOUNT; then
		grep -q '^CONFIG_NOMOUNT=y' "$OUT/.config" || die "CONFIG_NOMOUNT could not be enabled"
	fi
}

package() {
	local ak3="$WORK/AnyKernel3" stage="$OUT/ak3" sha release name
	info "Packing flashable zip"
	fetch_repo "$AK3_REPO" "$AK3_REF" "$ak3"

	rm -rf "$stage" && mkdir -p "$stage" "$DIST"
	cp -r "$ak3"/tools "$ak3"/META-INF "$stage"/
	cp "$ak3"/LICENSE "$stage"/ 2>/dev/null || true
	cp wonderful/anykernel.sh "$stage"/anykernel.sh
	cp "$OUT/arch/arm64/boot/Image" "$stage"/Image
	# Samsung keeps the device tree image in the boot image's "extra" area;
	# AnyKernel3 puts a file named "dt" there.
	cp "$OUT/arch/arm64/boot/dtb.img" "$stage"/dt

	release="$(cat "$OUT/include/config/kernel.release")"
	sed -i \
		-e "s|^kernel.string=.*|kernel.string=Wonderful Kernel $PROJECT_VERSION ($VARIANT) $release|" \
		-e "s|^device.name1=.*|device.name1=$DEVICE|" \
		-e "s|^device.name2=.*|device.name2=$MODEL|" \
		-e "s|@MODEL@|$MODEL|g" \
		-e "s|@DEVICE_NAME@|$DEVICE_NAME|g" \
		"$stage"/anykernel.sh

	sha="$(git rev-parse --short HEAD 2>/dev/null || echo local)"
	local build_date lto_label channel kvm_label
	build_date="${WONDERFUL_BUILD_DATE:-$(date -u +'%Y-%m-%d %H:%M UTC')}"
	if grep -q '^CONFIG_LTO_CLANG=y' "$OUT/.config"; then
		if grep -q '^CONFIG_THINLTO=y' "$OUT/.config"; then
			lto_label="Clang ThinLTO"
		else
			lto_label="Clang Full LTO"
		fi
	else
		lto_label="None"
	fi
	if [ "$ROOT" = sukisu ] || [ "$ROOT" = bakasu ]; then
		channel="${WONDERFUL_CHANNEL:-experimental}"
	else
		channel="${WONDERFUL_CHANNEL:-beta}"
	fi
	if grep -q '^CONFIG_KVM=y' "$OUT/.config"; then
		kvm_label="ARM64 EL2 nVHE (Exynos 9810)"
	else
		kvm_label="disabled"
	fi

	if [ -f "$OUT/wonderful_build_info.txt" ]; then
		cp "$OUT/wonderful_build_info.txt" "$stage/build_info"
	else
		cat >"$stage/build_info" <<EOF
version=$PROJECT_VERSION
channel=$channel
developer=${WONDERFUL_DEVELOPER:-Phapoom Saksri}
github=${WONDERFUL_GITHUB:-blueskychan-dev}
build_date=$build_date
commit=$sha
variant=$VARIANT
device=$DEVICE
url=${WONDERFUL_URL:-https://github.com/wonderful-mobile/android_kernel_samsung_exynos9810/releases}
EOF
	fi

	name="Wonderful-$PROJECT_VERSION-$MODEL-$VARIANT-$sha.zip"
	rm -f "$DIST/$name" "$DIST/$name.sha256"
	(cd "$stage" && zip -qr9 "$DIST/$name" .)
	(cd "$DIST" && sha256sum "$name" > "$name.sha256")

	cat >"$DIST/${name%.zip}.txt" <<EOF
Wonderful Kernel $PROJECT_VERSION for $DEVICE_NAME ($MODEL, $DEVICE)
Variant:  $VARIANT
Kernel:   $release
Source:   $sha
LTO:      $lto_label
Root:     $ROOT ${DRIVER_REF:-}
SUSFS:    $SUSFS
NoMount:  $($NOMOUNT && echo "v2.3.1" || echo "no")
Undervolt:${UV_CMDLINE:- none}
Tuning:   ${EXPERIMENTAL:-default}
SELinux:  $($PERMISSIVE && echo "always permissive" || echo "enforcing (ROM decides)")
Built:    $build_date
EOF
	ok "Flashable zip: dist/$name"
}

# -------------------------------------------------------------------- main --

export ARCH=arm64
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-$(whoami)}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-wonderful}"
# Reproducible version string: use the commit date, not the build time.
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(git log -1 --format=%cd --date=rfc 2>/dev/null || date -R)}"
export "$(device_mach_var "$DEVICE" "$REGION")=y"

if [ -L drivers/kernelsu ] || grep -q 'kernelsu' drivers/Makefile; then
	info "Removing a root driver left over from an earlier, interrupted build"
	restore_tree
fi
if $CLEANUP_ONLY; then
	ok "Source tree is clean"
	exit 0
fi

info "Wonderful Kernel $PROJECT_VERSION for the $DEVICE_NAME ($MODEL): $VARIANT"
$CLEAN && { info "Cleaning out/$DEVICE-$REGION"; rm -rf "$OUT"; }
# The tree must not contain an in-tree build, or out-of-tree builds fail.
[ -f .config ] && die "found .config in the source tree from an in-tree build. Run 'make mrproper' first."

fetch_toolchain
setup_root
setup_nomount
setup_experimental
configure

# Generate embedded root-only build_info header (and sign with P-256 key if present).
generate_build_info() {
	local sha dev_name gh_user chan bdate url sign_key key_id sig payload
	sha="$(git rev-parse --short=8 HEAD 2>/dev/null || echo local)"
	dev_name="${WONDERFUL_DEVELOPER:-Phapoom Saksri}"
	gh_user="${WONDERFUL_GITHUB:-blueskychan-dev}"
	if [ "$ROOT" = sukisu ] || [ "$ROOT" = bakasu ]; then
		chan="${WONDERFUL_CHANNEL:-experimental}"
	else
		chan="${WONDERFUL_CHANNEL:-beta}"
	fi
	bdate="$(date '+%Y-%m-%d %H:%M %z')"
	WONDERFUL_BUILD_DATE="$bdate"
	url="${WONDERFUL_URL:-https://github.com/wonderful-mobile/android_kernel_samsung_exynos9810/releases}"
	sign_key="${WONDERFUL_SIGNING_KEY:-$HOME/.config/wonderful/signing.key}"
	key_id="${WONDERFUL_KEY_ID:-blueskychan-dev}"
	sig=""
	if [ -f "$sign_key" ]; then
		if command -v openssl >/dev/null 2>&1; then
			sig="$(printf 'build_date=%s\nchannel=%s\ncommit=%s\ndeveloper=%s\ndevice=%s\ngithub=%s\nvariant=%s\nversion=%s\n' \
				"$bdate" "$chan" "$sha" "$dev_name" "$DEVICE" "$gh_user" "$VARIANT" "$PROJECT_VERSION" \
				| openssl dgst -sha256 -sign "$sign_key" | base64 -w0)"
		elif command -v nix-shell >/dev/null 2>&1; then
			sig="$(printf 'build_date=%s\nchannel=%s\ncommit=%s\ndeveloper=%s\ndevice=%s\ngithub=%s\nvariant=%s\nversion=%s\n' \
				"$bdate" "$chan" "$sha" "$dev_name" "$DEVICE" "$gh_user" "$VARIANT" "$PROJECT_VERSION" \
				| nix-shell -p openssl --run "openssl dgst -sha256 -sign '$sign_key' | base64 -w0")"
		fi
	fi
	{
		printf 'version=%s\n' "$PROJECT_VERSION"
		printf 'channel=%s\n' "$chan"
		printf 'developer=%s\n' "$dev_name"
		printf 'github=%s\n' "$gh_user"
		printf 'build_date=%s\n' "$bdate"
		printf 'commit=%s\n' "$sha"
		printf 'variant=%s\n' "$VARIANT"
		printf 'device=%s\n' "$DEVICE"
		if [ -n "$sig" ]; then
			printf 'key_id=%s\n' "$key_id"
			printf 'signature=%s\n' "$sig"
			info "Signed build_info with key_id=$key_id" >&2
		fi
		printf 'url=%s\n' "$url"
	} >"$OUT/wonderful_build_info.txt"
	{
		echo '/* Auto-generated by build.sh — embedded in .rodata, exposed only via root prctl supercall */'
		echo '#define WONDERFUL_BUILD_INFO_STR \'
		while IFS= read -r line; do
			printf '\t"%s\\n" \\\n' "$line"
		done <"$OUT/wonderful_build_info.txt"
		echo '	""'
	} >"$SRC/kernel/wonderful_build_info.h"
}
generate_build_info

# dtb.img collects every .dtb in the build directory, so drop old ones.
rm -f "$OUT"/arch/arm64/boot/dts/exynos/*.dtb "$OUT/arch/arm64/boot/dtb.img"

info "Building with $JOBS jobs (clang $(clang --version | head -1 | grep -o 'clang version [0-9.]*' | cut -d' ' -f3))"
start=$SECONDS
# Only what goes into the zip (the default target would also gzip Image).
LOG="$OUT/build.log"
EXTRA_ARGS=()
$QUIET && EXTRA_ARGS+=(KCFLAGS=-w)
# ccache speeds up rebuilds (with ThinLTO it caches the bitcode stage).
command -v ccache >/dev/null && EXTRA_ARGS+=(CC="ccache clang")
if ! make "${MAKE_ARGS[@]}" "${EXTRA_ARGS[@]}" -j"$JOBS" Image dtb.img 2>&1 | tee "$LOG"; then
	die "build failed, see ${LOG#"$SRC"/}"
fi
[ -f "$OUT/arch/arm64/boot/Image" ] || die "build finished but arch/arm64/boot/Image is missing"
[ -f "$OUT/arch/arm64/boot/dtb.img" ] || die "build finished but arch/arm64/boot/dtb.img is missing"
ok "Kernel built in $(((SECONDS - start) / 60))m $(((SECONDS - start) % 60))s: $(strings "$OUT/arch/arm64/boot/Image" | grep -m1 'Linux version [0-9]' | cut -d' ' -f1-3)"

$PACKAGE && package
exit 0
