### AnyKernel3 script for Wonderful Kernel (Exynos 9810: Galaxy S9, S9+, Note9)
## Made for stock One UI and One UI ports. build.sh fills in the device
## (device.name1), model (device.name2) and the @...@ placeholders.
## Based on AnyKernel3 by osm0sis @ xda-developers

### AnyKernel setup
# global properties
properties() { '
kernel.string=Wonderful Kernel
# One UI port ROMs (e.g. DuhanROM) spoof ro.product.device; the bootloader
# check below verifies the real hardware model (@MODEL@).
do.devicecheck=0
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=
device.name2=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties


### AnyKernel install
# boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=0;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

# The S9, S9+ and Note9 share a codename family, and F (international) and
# N (Korean) models need different kernels. Check the bootloader version,
# which starts with the model number, e.g. N960FXXU...
bootloader=$(getprop ro.boot.bootloader);
[ "$bootloader" ] || bootloader=$(sed -n 's/.*androidboot.bootloader=\([^ ]*\).*/\1/p' /proc/cmdline);
case "$bootloader" in
  @MODEL@*) ui_print "Detected @DEVICE_NAME@ ($bootloader)";;
  "") ui_print "Could not read the bootloader version; trusting the device check.";;
  *) abort "This zip is for the @DEVICE_NAME@ (@MODEL@), but this phone is $bootloader. Aborting...";;
esac;

# Only the kernel Image and the device tree image ("dt", stored in the boot
# image's extra area) are replaced. The ramdisk (and any root already
# patched into it) is left exactly as it is.
split_boot;
flash_boot;

# Publish root-only build metadata for Wonderful Kernel Manager (zero Play Integrity exposure).
if [ -f "$home/build_info" ] && [ -d /data/adb ]; then
  mkdir -p /data/adb/wonderful 2>/dev/null;
  cp -f "$home/build_info" /data/adb/wonderful/build_info 2>/dev/null &&
    chmod 0600 /data/adb/wonderful/build_info 2>/dev/null &&
    ui_print "Installed Wonderful build_info";
fi;
## end boot install
