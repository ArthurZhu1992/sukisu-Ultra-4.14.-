#!/usr/bin/env bash
# Fetch the kernel source tree.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORKSPACE=${WORKSPACE:?WORKSPACE must be set}
KERNEL_DIR="${WORKSPACE}/android-kernel"

group "Cloning kernel source"
info "${KERNEL_SOURCE} @ ${KERNEL_SOURCE_BRANCH}"

ref_exists "$KERNEL_SOURCE" "$KERNEL_SOURCE_BRANCH" \
	|| die "branch/tag '${KERNEL_SOURCE_BRANCH}' does not exist in ${KERNEL_SOURCE}"

rm -rf "$KERNEL_DIR"
retry 3 git clone -q --recursive --depth=1 \
	-b "$KERNEL_SOURCE_BRANCH" "$KERNEL_SOURCE" "$KERNEL_DIR" \
	|| die "failed to clone ${KERNEL_SOURCE}"

# OnePlus OSS 内核树里许多符号链接指向 vendor/oplus/**（闭源，不在 kernel 仓库里）。
# 另有配套仓库提供这份 vendor 树；没有它 modbuiltin 会在 arch/arm64/kernel/rootguard 等处失败。
if [ -n "${KERNEL_VENDOR_SOURCE:-}" ] && [ "${KERNEL_VENDOR_SOURCE:-}" != "none" ]; then
	info "cloning vendor tree ${KERNEL_VENDOR_SOURCE} @ ${KERNEL_SOURCE_BRANCH}"
	rm -rf "${WORKSPACE}/vendor_tmp"
	retry 3 git clone -q --depth=1 -b "${KERNEL_SOURCE_BRANCH}" "${KERNEL_VENDOR_SOURCE}" "${WORKSPACE}/vendor_tmp" \
		|| die "failed to clone ${KERNEL_VENDOR_SOURCE}"
	VENDOR_DEST="$(cd "${KERNEL_DIR}/arch/arm64/kernel" && cd ../../../../../ && pwd)/vendor"
	mkdir -p "${VENDOR_DEST}"
	cp -a "${WORKSPACE}/vendor_tmp/vendor/." "${VENDOR_DEST}/"
	rm -rf "${WORKSPACE}/vendor_tmp"
	ok "vendor tree merged into ${KERNEL_DIR}/vendor"
fi

# KernelSU forks compute their version from the commit count, and several
# read it straight out of the enclosing git repo. A depth-1 clone reports 1
# commit, which produces a nonsense version. Unshallow just enough to count.
if [ -f "${KERNEL_DIR}/.git/shallow" ]; then
	debug "kernel tree is shallow; that is fine for building"
fi

KVER=$(kernel_version "$KERNEL_DIR") \
	|| die "could not read VERSION/PATCHLEVEL from ${KERNEL_DIR}/Makefile -- is this a kernel tree?"
export_env KERNEL_VERSION "$KVER"
export_env KERNEL_DIR "$KERNEL_DIR"
ok "kernel source ready (Linux ${KVER})"
summary "| Kernel | \`${KERNEL_SOURCE##*/}\` @ \`${KERNEL_SOURCE_BRANCH}\` (Linux ${KVER}) |"

# LOCALVERSION is used purely to decorate artifact names.
if is_true "${ADD_LOCALVERSION_TO_FILENAME:-false}" && [ -f "${KERNEL_DIR}/localversion" ]; then
	export_env LOCALVERSION "$(cat "${KERNEL_DIR}/localversion")"
else
	export_env LOCALVERSION ""
fi
endgroup
