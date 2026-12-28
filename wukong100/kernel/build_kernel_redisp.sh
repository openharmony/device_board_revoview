#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# Builds the Wukong100 kernel with the Redisp display driver.  The kernel
# action of BUILD.gn runs this file in place of build_kernel.sh when
# redisp_wukong100_kernel is true: from the root build directory, with the
# same arguments.
#
#   build_kernel_redisp.sh <kernel source, relative to the build dir>
#       <product name> <root build dir, absolute> <userdebug|user> [...]
#
# It runs the steps of the build_kernel.sh beside it, as that file stands,
# with all of the arguments: those after the fourth are that file's alone.
# It makes the kernel twice where that file makes it once.  At the line
# ./make_ohos.sh, that is after the board defconfig, the vendor kernel
# patch, HDF and the common modules, it
#
#   0. checks that the patch applies to the generated tree, with a dry
#      run, so that a patch that does not is refused before a kernel is
#      made;
#   1. runs ./make_ohos.sh: the vendor's kernel, without Redisp;
#   2. keeps the Image and the device tree blobs of that kernel in
#      mkboot/dist/redisp_stock of the generated kernel tree, with their
#      sha256 in SHA256SUMS there.  They are for the updater, which draws
#      through the vendor's display driver and so stays on the vendor's
#      kernel and device tree; make_boot_updater_redisp.sh packs them;
#   3. applies
#
#        <OH root>/kernel/linux/patches/linux-6.6/redisp_patch/redisp.patch
#
#      once to the generated kernel tree, <root build dir>/kernel/src_tmp/
#      linux-6.6, with "patch -p1", zero fuzz and no reverse application;
#   4. runs ./make_ohos.sh, the line of build_kernel.sh: the Redisp
#      kernel, for which the kernel build makes again what the patch
#      changed.
#
# What build_kernel.sh writes, this build writes to the same places.  The
# files more are mkboot/dist/redisp_stock and redisp_patch.applied at the
# top of the generated tree, which names the patch that is in it; they go
# with the tree when the next kernel build of either selection removes
# that.  build_kernel.sh, the base kernel checkout and
# p7885_patch/kernel.patch are read and stay as they are.
#
# The build stops with exit status 1 and a line "build_kernel_redisp: ..."
# on stderr
#
#   - before anything is removed, when the patch is missing, is not a
#     Redisp kernel patch of format 1 or does not have the sha256 that its
#     own text states (a damaged file), and when build_kernel.sh does not
#     have exactly one "./make_ohos.sh" line;
#   - at step 0 and again at step 3, when the tree already holds Redisp (a
#     second application) and when a hunk does not apply exactly; at
#     step 3 also when the application leaves a reject or backup file
#     that was not there before (the vendor patch itself creates
#     arch/arm64/boot/dts/sprd/Makefile.rej, which does not count);
#   - at step 1, when the first make fails, with its exit status;
#   - at step 2, when the first make left no mkboot/dist/Image or no
#     device tree blob;
#   - at the end, when the steps ran through without step 2 or step 3,
#     when a kept file is no longer the file that was kept, and when the
#     second make left the vendor's kernel or the vendor's device tree
#     blobs, byte for byte.
#
# Every kernel build removes hdf_hcs.hcb from the product's sources and
# writes it again.  A build that stops gets the file back as it was.

set -u

ME=build_kernel_redisp
# Below the OH root.
PATCH_PATH=kernel/linux/patches/linux-6.6/redisp_patch/redisp.patch
# Below the generated kernel tree: what make_ohos.sh fills, and the
# vendor's kernel that step 2 keeps there.
DIST=mkboot/dist
KEEP=$DIST/redisp_stock

msg() {
	echo "$ME: $*" >&2
}

die() {
	msg "$*"
	exit 1
}

# $1: the patch.  Stops unless it is a whole Redisp kernel patch; sets
# P_SUM, its sha256, and P_COMMIT, P_TREE, P_PROFILE, P_NEW, P_CHANGED and
# P_BASELINE ("<sha256>  <path>" lines) from its text.
read_patch() {
	local at head want have

	[ -f "$1" ] ||
		die "missing patch: $1 is not a file ($PATCH_PATH of the OH tree, from the kernel patches repository)"
	[ -r "$1" ] && [ -s "$1" ] || die "$1 is empty or cannot be read"
	at=$(grep -n -m 1 '^# redisp-body-sha256: ' "$1" | cut -d: -f1)
	[ -n "$at" ] ||
		die "$1 is not a Redisp kernel patch of format 1: no redisp-body-sha256 line (damaged, or an earlier release)"
	head=$(sed -n "1,${at}p" "$1")
	[ "$(printf '%s\n' "$head" | sed -n 's/^# redisp-patch-format: //p')" = 1 ] ||
		die "$1 is not a Redisp kernel patch of format 1"
	want=${head##*# redisp-body-sha256: }
	have=$(tail -n "+$((at + 1))" "$1" | sha256sum | cut -d' ' -f1)
	[ "$have" = "$want" ] ||
		die "damaged patch: what follows line $at of $1 has the sha256 $have, the patch states $want"
	P_COMMIT=$(printf '%s\n' "$head" | sed -n 's/^# redisp-commit: //p')
	P_TREE=$(printf '%s\n' "$head" | sed -n 's/^# redisp-tree: //p')
	P_PROFILE=$(printf '%s\n' "$head" | sed -n 's/^# redisp-profile: //p')
	P_NEW=$(printf '%s\n' "$head" | sed -n 's/^# redisp-new-files: //p')
	P_CHANGED=$(printf '%s\n' "$head" | sed -n 's/^# redisp-changed-files: //p')
	P_BASELINE=$(printf '%s\n' "$head" | sed -n 's/^# redisp-baseline: //p')
	case $P_NEW:$P_CHANGED in
	*[!0-9:]* | :* | *:) die "$1 does not state how many files it holds" ;;
	esac
	[ -n "$P_PROFILE" ] && [ -n "$P_TREE" ] && [ -n "$P_BASELINE" ] ||
		die "$1 does not state its tree, its profile or the files it changes"
	P_SUM=$(sha256sum < "$1" | cut -d' ' -f1)
}

# Reject and backup files below the current directory.
litter() {
	find . \( -name '*.rej' -o -name '*.orig' \) | LC_ALL=C sort
}

# Steps 0 and 3: $1 the generated kernel tree, $2 the patch, $3 the record.
# Without a record this is step 0: everything up to the dry run.
apply_patch() {
	local tree=$1 patch=$2 record=$3 before after out sum path have n notes=

	read_patch "$patch"
	cd -- "$tree" || die "cannot enter the kernel tree $tree"
	if [ -e drivers/gpu/redisp ] || [ -L drivers/gpu/redisp ]; then
		die "second application: $tree/drivers/gpu/redisp is there before the patch is applied (Redisp in the base kernel, in another patch, or put in by a local hook of build_kernel.sh); the patch goes once into a tree without it"
	fi
	while read -r sum path; do
		[ -n "$path" ] || continue
		[ -f "$path" ] ||
			die "the kernel tree $tree has no $path, which the patch changes"
		have=$(sha256sum < "$path" | cut -d' ' -f1)
		if [ "$have" != "$sum" ]; then
			msg "note: $path is not the file the patch was made against (sha256 $have); its hunk has to apply exactly all the same"
			notes=", with notes"
		fi
	done <<< "$P_BASELINE"

	before=$(litter)
	out=$(patch -p1 --forward --fuzz=0 --dry-run -i "$patch" < /dev/null 2>&1) || {
		printf '%s\n' "$out" | grep -v '^checking file ' | sed -n '1,40p' |
			sed "s/^/$ME: patch: /" >&2
		case $out in
		*'previously applied'*)
			die "second application: $tree already holds what the patch adds; nothing was changed"
			;;
		esac
		die "$patch does not apply exactly to $tree (patch -p1, zero fuzz): nothing was changed; the patch was made against another kernel baseline"
	}
	if [ -z "$record" ]; then
		msg "$patch applies to $tree (dry run$notes); the vendor's kernel is made first, for the updater"
		return 0
	fi
	out=$(patch -p1 --forward --fuzz=0 --no-backup-if-mismatch -i "$patch" < /dev/null 2>&1) || {
		printf '%s\n' "$out" | grep -v '^patching file ' | sed -n '1,40p' |
			sed "s/^/$ME: patch: /" >&2
		die "patch failed on $tree after a clean dry run; the tree is partly patched"
	}
	after=$(litter)
	[ "$after" = "$before" ] ||
		die "the application left reject or backup files in $tree: $(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')"
	n=$(find drivers/gpu/redisp -type f | wc -l)
	[ "$n" -eq "$P_NEW" ] ||
		die "$tree/drivers/gpu/redisp holds $n files, the patch states $P_NEW"

	{
		echo "patch-sha256: $P_SUM"
		echo "redisp-commit: $P_COMMIT"
		echo "redisp-tree: $P_TREE"
		echo "redisp-profile: $P_PROFILE"
	} > "$record" || die "cannot write $record"
	msg "applied $patch (sha256 $P_SUM, Redisp commit $P_COMMIT, profile $P_PROFILE): $P_NEW new and $P_CHANGED changed files$notes"
}

# Step 2: $1 the generated kernel tree, in which the vendor's kernel was
# just made.
keep_stock() {
	local tree=$1 n

	cd -- "$tree" || die "cannot enter the kernel tree $tree"
	if [ -e drivers/gpu/redisp ] || [ -L drivers/gpu/redisp ]; then
		die "the kernel for the updater has to be the vendor's, and $tree/drivers/gpu/redisp is there before the patch is applied (Redisp in the base kernel, in another patch, or put in by a local hook of build_kernel.sh)"
	fi
	[ -s "$DIST/Image" ] ||
		die "the first ./make_ohos.sh left no $DIST/Image in $tree: there is no vendor's kernel to keep for the updater"
	n=$(find "$DIST" -maxdepth 1 -type f -name '*.dtb' | wc -l)
	[ "$n" -ge 1 ] ||
		die "the first ./make_ohos.sh left no device tree blob in $tree/$DIST: there is no vendor's device tree to keep for the updater"
	rm -rf -- "$KEEP" && mkdir -- "$KEEP" &&
		cp -p -- "$DIST/Image" "$DIST"/*.dtb "$KEEP/" &&
		(cd -- "$KEEP" && sha256sum -- Image *.dtb > SHA256SUMS) ||
		die "cannot keep the vendor's kernel in $tree/$KEEP"
	msg "kept the vendor's kernel (sha256 $(sha256sum < "$KEEP/Image" | cut -d' ' -f1)) and $n device tree blob(s) in $tree/$KEEP for the updater"
}

if [ "${1:-}" = --dry-run ]; then
	[ "$#" -eq 3 ] || die "usage: $ME.sh --dry-run <kernel tree> <patch>"
	apply_patch "$2" "$3" ''
	exit 0
fi

if [ "${1:-}" = --keep-stock ]; then
	[ "$#" -eq 2 ] || die "usage: $ME.sh --keep-stock <kernel tree>"
	keep_stock "$2"
	exit 0
fi

if [ "${1:-}" = --apply ]; then
	[ "$#" -eq 4 ] || die "usage: $ME.sh --apply <kernel tree> <patch> <record>"
	apply_patch "$2" "$3" "$4"
	exit 0
fi

if [ "$#" -lt 4 ]; then
	echo "usage: $ME.sh <kernel source, relative to the build dir> <product name> <root build dir> <userdebug|user> [more arguments of build_kernel.sh]" >&2
	exit 2
fi

case $3 in
/*) ;;
*) die "the root build dir $3 is not an absolute path" ;;
esac
HERE=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) ||
	die "cannot find the directory of this script"
SELF=$HERE/$(basename -- "${BASH_SOURCE[0]}")
STOCK=$HERE/build_kernel.sh
ROOT_BUILD_DIR=$3
# The OH root as build_kernel.sh derives it; by its name when it is there.
ROOT_DIR=$(CDPATH= cd -P -- "$ROOT_BUILD_DIR/../.." 2> /dev/null && pwd -P) ||
	ROOT_DIR=$ROOT_BUILD_DIR/../..
PATCH=$ROOT_DIR/$PATCH_PATH
TREE=$ROOT_BUILD_DIR/kernel/src_tmp/linux-6.6
RECORD=$TREE/redisp_patch.applied
HCB=$ROOT_DIR/vendor/revoview/$2/hdf_config/khdf/hdf_hcs.hcb
HEX=${HCB%/*}/hdf_hcs_hex.c

# ---- before anything is removed -------------------------------------------

[ -f "$STOCK" ] ||
	die "$STOCK is missing; this script runs the steps of the board's build_kernel.sh"
n=$(grep -c -E '^[[:blank:]]*\./make_ohos\.sh[[:blank:]]*$' "$STOCK")
[ "$n" -eq 1 ] ||
	die "$STOCK has $n lines \"./make_ohos.sh\", expected one: the Redisp patch is applied immediately before that step"
read_patch "$PATCH"

# The steps of build_kernel.sh with the four steps more ahead of its
# ./make_ohos.sh line.  They run this file again, so a step is the same
# code whoever starts it.
STEP=$(printf 'bash %q --apply %q %q %q' "$SELF" "$TREE" "$PATCH" "$RECORD")
FIRST=$(printf 'bash %q --dry-run %q %q || exit 1\n./make_ohos.sh || exit $?\nbash %q --keep-stock %q || exit 1' \
	"$SELF" "$TREE" "$PATCH" "$SELF" "$TREE")
STEPS=$(STEP=$STEP FIRST=$FIRST awk '
	/^[[:blank:]]*\.\/make_ohos\.sh[[:blank:]]*$/ { print ENVIRON["FIRST"]; print ENVIRON["STEP"] }
	{ print }' "$STOCK") || die "cannot read $STOCK"

# ---- the build ------------------------------------------------------------

SAVED=
HAD_HEX=0
[ ! -e "$HEX" ] || HAD_HEX=1
if [ -f "$HCB" ]; then
	SAVED=$(mktemp) || die "cannot make a temporary file"
	cp -p -- "$HCB" "$SAVED" || die "cannot copy $HCB"
fi
trap '[ -z "$SAVED" ] || rm -f -- "$SAVED"' EXIT
# The steps get the signal too; this script goes on when they have ended.
trap : INT TERM

# hdf_hcs.hcb as it was, and no hdf_hcs_hex.c that this build left beside it.
put_back() {
	if [ -n "$SAVED" ] && ! cmp -s -- "$SAVED" "$HCB"; then
		if cp -p -- "$SAVED" "$HCB"; then
			msg "put $HCB back as it was before the build"
		else
			msg "cannot put $HCB back as it was before the build"
		fi
	fi
	[ "$HAD_HEX" -eq 1 ] || rm -f -- "$HEX"
}

rm -f -- "$RECORD" || die "cannot remove $RECORD"
rc=0
# $0 of the steps is the file they come from.
bash -c "$STEPS" "$STOCK" "$@" || rc=$?
if [ "$rc" -ne 0 ]; then
	put_back
	die "the kernel build stopped with exit status $rc"
fi
if ! grep -qsxF "patch-sha256: $P_SUM" "$RECORD"; then
	put_back
	die "the steps of $STOCK ran through without applying $PATCH: the kernel in $ROOT_BUILD_DIR is not a Redisp kernel"
fi
if ! (cd -- "$TREE/$KEEP" 2> /dev/null && sha256sum --quiet --strict -c SHA256SUMS > /dev/null 2>&1); then
	put_back
	die "the steps of $STOCK ran through without the vendor's kernel in $TREE/$KEEP, or a file there is no longer the file that was kept: the updater images cannot be packed"
fi
if cmp -s -- "$TREE/$KEEP/Image" "$TREE/$DIST/Image"; then
	put_back
	die "the kernel in $TREE/$DIST is the vendor's kernel byte for byte: the second ./make_ohos.sh did not make the Redisp kernel"
fi
same=1
for f in "$TREE/$KEEP"/*.dtb; do
	cmp -s -- "$f" "$TREE/$DIST/${f##*/}" || same=0
done
if [ "$same" -eq 1 ]; then
	put_back
	die "the device tree blobs in $TREE/$DIST are the vendor's byte for byte: the second ./make_ohos.sh did not make the Redisp device tree"
fi
msg "kernel built with $PATCH (sha256 $P_SUM); record in $RECORD; the vendor's kernel for the updater in $TREE/$KEEP"
