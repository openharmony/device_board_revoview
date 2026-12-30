#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# Packs the updater boot images of a Wukong100 build with the Redisp
# kernel.  The make_boot_updater_image action of BUILD.gn runs this file in
# place of make-build.sh when redisp_wukong100_kernel is true, with the same
# two arguments:
#
#   make_boot_updater_redisp.sh <root build dir, absolute> updater
#
# The updater draws through the vendor's DRM driver, and the Redisp device
# tree takes the panel away from that driver.  So the updater keeps the
# vendor's kernel and the vendor's device tree.  build_kernel_redisp.sh
# makes the vendor's kernel before it applies the Redisp patch and keeps
# the Image and the device tree blobs of that kernel in
#
#   <root build dir>/kernel/src_tmp/linux-6.6/mkboot/dist/redisp_stock
#
# This script packs them with the updater ramdisk:
#
#   boot-updater.img          the vendor's kernel, updater.img
#   vendor_boot_updater.img   the vendor's device tree, updater.img
#
# It runs the board's make_boot.sh, as build_kernel.sh copied it into the
# kernel tree, with the argument "updater", in a directory of its own
# beside the kernel tree (src_tmp/redisp_updater) that holds the kept
# files under the names make_boot.sh reads.  The files of the normal boot
# images in the kernel tree, mkboot/dist/Image and mkboot/dist/dtb.img,
# are read by nobody here and stay what they are.  make_boot.sh copies the
# two images to <root build dir>/packages/phone/images, as it does for the
# vendor's build.
#
# The build stops with exit status 1 and a line
# "make_boot_updater_redisp: ..." on stderr when the kernel tree is not
# the one build_kernel_redisp.sh made, when a kept file is missing or is
# not the file that was kept, when updater.img is missing, and when a tool
# of the board fails.

set -u

ME=make_boot_updater_redisp

msg() {
	echo "$ME: $*" >&2
}

die() {
	msg "$*"
	exit 1
}

if [ "$#" -ne 2 ] || [ "$2" != updater ]; then
	echo "usage: $ME.sh <root build dir> updater" >&2
	exit 2
fi
case $1 in
/*) ;;
*) die "the root build dir $1 is not an absolute path" ;;
esac
RBD=$1
TREE=$RBD/kernel/src_tmp/linux-6.6
KEPT=$TREE/mkboot/dist/redisp_stock
WORK=$RBD/kernel/src_tmp/redisp_updater
IMAGES=$RBD/packages/phone/images

[ -f "$TREE/redisp_patch.applied" ] ||
	die "$TREE is not a kernel tree that build_kernel_redisp.sh made (no redisp_patch.applied)"
[ -f "$KEPT/SHA256SUMS" ] && [ -f "$KEPT/Image" ] ||
	die "$KEPT does not hold the vendor's kernel: build_kernel_redisp.sh keeps it there before it applies the Redisp patch"
(cd -- "$KEPT" && sha256sum --quiet --strict -c SHA256SUMS > /dev/null 2>&1) ||
	die "a file of $KEPT is not the file build_kernel_redisp.sh kept"
n=$(find "$KEPT" -maxdepth 1 -type f -name '*.dtb' | wc -l)
[ "$n" -ge 1 ] || die "$KEPT holds no device tree blob"
[ -f "$IMAGES/updater.img" ] || die "$IMAGES/updater.img is missing"
[ -f "$TREE/make_boot.sh" ] && [ -x "$TREE/mkboot/bin/mkdtimg" ] ||
	die "$TREE has no make_boot.sh or no mkboot/bin/mkdtimg"

rm -rf -- "$WORK" || die "cannot remove $WORK"
mkdir -p -- "$WORK/mkboot/dist" || die "cannot make $WORK"
ln -s "$TREE/mkboot/bin" "$WORK/mkboot/bin" &&
	cp -p -- "$TREE/make_boot.sh" "$WORK/make_boot.sh" &&
	cp -p -- "$KEPT/Image" "$WORK/mkboot/dist/Image" &&
	cp -f -- "$IMAGES/updater.img" "$WORK/mkboot/dist/updater.img" ||
	die "cannot fill $WORK"
[ ! -e "$TREE/mkboot/lib64" ] || ln -s "$TREE/mkboot/lib64" "$WORK/mkboot/lib64" ||
	die "cannot fill $WORK"

cd -- "$WORK" || die "cannot enter $WORK"
# The table of the vendor's blobs, made as make_boot.sh makes the table of
# the normal boot image.
./mkboot/bin/mkdtimg create ./mkboot/dist/dtb.img "$KEPT"/*.dtb ||
	die "mkdtimg failed on the device tree blobs of $KEPT"
rm -f -- "$IMAGES/boot-updater.img" "$IMAGES/vendor_boot_updater.img"
./make_boot.sh updater || die "make_boot.sh updater failed in $WORK"
for f in boot-updater.img vendor_boot_updater.img; do
	[ -s "$WORK/$f" ] && cmp -s -- "$WORK/$f" "$IMAGES/$f" ||
		die "make_boot.sh left no $f in $IMAGES"
done
msg "updater images packed with the vendor's kernel (sha256 $(sha256sum < "$KEPT/Image" | cut -d' ' -f1)) and $n device tree blob(s) of $KEPT"
