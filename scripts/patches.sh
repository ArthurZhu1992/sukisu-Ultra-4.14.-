#!/usr/bin/env bash
# Kernel source patching: SUSFS, path_umount backport, hide_stuff, manual hooks.
#
# Everything here is idempotent and version-aware. Each step is skipped with a
# clear message when it is unnecessary (feature already present) rather than
# failing, because these trees are frequently already partially patched.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
# Resolved from this file's location, not $PWD -- several helpers below run
# with the working directory changed into the kernel tree.
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ====================================================================== SUSFS

# susfs_branch_for KVER -- map a kernel version onto a susfs4ksu branch.
#
# susfs4ksu is branched per kernel version. The GKI branches are named after
# the Android release they ship with; where a kernel version spans two Android
# releases (5.10 -> android12/android13, 5.15 -> android13/android14) we pick
# the older, which is the one the vast majority of trees are based on.
# Override with SUSFS_BRANCH when that guess is wrong.
susfs_branch_for() {
	case "$1" in
		4.9)  echo "kernel-4.9" ;;
		4.14) echo "kernel-4.14" ;;
		4.19) echo "kernel-4.19" ;;
		5.4)  echo "kernel-5.4" ;;
		5.10) echo "gki-android12-5.10" ;;
		5.15) echo "gki-android13-5.15" ;;
		6.1)  echo "gki-android14-6.1" ;;
		6.6)  echo "gki-android15-6.6" ;;
		6.12) echo "gki-android16-6.12" ;;
		*)    echo "" ;;
	esac
}

susfs_apply() {
	local repo=${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}
	local branch=${SUSFS_BRANCH:-auto}
	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version from ${KERNEL_DIR}/Makefile"

	group "Applying SUSFS"

	if [ "$branch" = "auto" ]; then
		branch=$(susfs_branch_for "$kver")
		[ -n "$branch" ] || die "no susfs4ksu branch is known for kernel ${kver}; set SUSFS_BRANCH explicitly.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"
		info "kernel ${kver} -> susfs branch '${branch}'"
	fi

	ref_exists "$repo" "$branch" \
		|| die "susfs4ksu has no branch '${branch}'.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"

	local susfs_dir="${WORKSPACE}/susfs4ksu"
	rm -rf "$susfs_dir"
	retry 3 git clone -q --depth=1 -b "$branch" "$repo" "$susfs_dir" \
		|| die "failed to clone ${repo} @ ${branch}"

	local kp="${susfs_dir}/kernel_patches"
	[ -d "$kp" ] || die "unexpected susfs4ksu layout: ${kp} missing"

	# 1. Drop in the SUSFS sources. The non-GKI branches carry sus_su.c too.
	info "copying SUSFS sources into the kernel tree"
	cp -v "${kp}/fs/"*.c              "${KERNEL_DIR}/fs/"            2>/dev/null || true
	cp -v "${kp}/include/linux/"*.h   "${KERNEL_DIR}/include/linux/" 2>/dev/null || true

	# 2. Patch the kernel itself.
	local kernel_patch="${kp}/50_add_susfs_in_${branch}.patch"
	[ -f "$kernel_patch" ] || {
		# Fall back to whatever 50_* patch the branch actually ships.
		kernel_patch=$(find "$kp" -maxdepth 1 -name '50_add_susfs_in_*.patch' | head -n1)
	}
	[ -n "$kernel_patch" ] && [ -f "$kernel_patch" ] \
		|| die "no 50_add_susfs_in_*.patch found in ${kp}"

	( cd "$KERNEL_DIR" && apply_patch "$kernel_patch" 1 ) \
		|| die "the SUSFS kernel patch did not apply cleanly.
       This usually means SUSFS_BRANCH does not match your kernel. Detected
       kernel ${kver}, used branch '${branch}'."

	# 3. Patch the KernelSU side -- but only when the variant does not already
	#    ship SUSFS support. SukiSU-Ultra's 'builtin' branch, for instance,
	#    declares CONFIG_KSU_SUSFS itself; applying the patch on top conflicts.
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	local ksu_patch="${kp}/KernelSU/10_enable_susfs_for_ksu.patch"

	if susfs_is_bundled; then
		info "${KSU_NAME:-the selected variant} already bundles SUSFS at ref '${KSU_REF_RESOLVED:-}'; skipping 10_enable_susfs_for_ksu.patch"
	elif [ ! -d "$ksu_dir" ]; then
		warn "KernelSU directory ${ksu_dir} not found; skipping the KernelSU-side SUSFS patch"
	elif [ ! -f "$ksu_patch" ]; then
		warn "branch ${branch} ships no KernelSU/10_enable_susfs_for_ksu.patch; skipping"
	else
		( cd "$ksu_dir" && apply_patch "$ksu_patch" 1 ) || {
			warn "the KernelSU-side SUSFS patch did not apply."
			warn "susfs4ksu's non-GKI branches were last updated in early 2025 and still"
			warn "target the old flat KernelSU layout; modern forks have since moved to a"
			warn "modular kernel/ tree. Try a variant/ref whose layout matches, or a fork"
			warn "that bundles SUSFS itself (e.g. KSU_VARIANT=sukisu-ultra KSU_REF=builtin)."
			die "SUSFS integration failed"
		}
	fi

	# Record the SUSFS version for the build summary.
	local sv
	sv=$(sed -nE 's/.*SUSFS_VERSION[[:space:]]+"([^"]+)".*/\1/p' \
		"${KERNEL_DIR}/include/linux/susfs.h" 2>/dev/null | head -n1)
	export_env SUSFS_VERSION "${sv:-unknown}"
	export_env SUSFS_BRANCH_RESOLVED "$branch"
	ok "SUSFS ${sv:-?} applied from branch ${branch}"
	summary "| SUSFS | \`${sv:-unknown}\` (branch \`${branch}\`) |"
	endgroup
}

# Does the selected variant+ref already contain SUSFS?
susfs_is_bundled() {
	local bundled=${KSU_SUSFS_BUNDLED_REFS:--} ref=${KSU_REF_RESOLVED:-}
	[ "$bundled" = "-" ] && return 1
	local r
	for r in $bundled; do
		[ "$r" = "$ref" ] && return 0
	done
	# Fall back to inspecting the tree, which is authoritative.
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	[ -d "$ksu_dir" ] && grep -rqs 'CONFIG_KSU_SUSFS\|config KSU_SUSFS' "${ksu_dir}/kernel/Kconfig" 2>/dev/null
}

susfs_defconfig() {
	local defconfig=$1
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"

	# The SUSFS option set is NOT stable across branches, so it is discovered
	# from the Kconfig that was actually patched in rather than hardcoded.
	#
	# Concretely: the GKI branches ship SUSFS v2.x, which declares SUS_MAP and
	# has dropped the AUTO_ADD_*/SUS_OVERLAYFS/HAS_MAGIC_MOUNT knobs. The
	# non-GKI branches are still on v1.5.5 (last touched early 2025), which is
	# the exact opposite: it has the AUTO_ADD_* family and no SUS_MAP. A
	# hardcoded list is therefore wrong on one side or the other -- and wrong
	# in the silent direction, since an unknown symbol in a defconfig is simply
	# dropped, leaving the feature off with no warning.
	local syms
	syms=$(grep -rhoE '^[[:space:]]*config[[:space:]]+KSU_SUSFS[A-Z_]*' \
			"$ksu_dir" "${KERNEL_DIR}/fs/Kconfig" "${KERNEL_DIR}/drivers/kernelsu" 2>/dev/null \
		| awk '{print $2}' | sort -u)

	if [ -z "$syms" ]; then
		die "found no KSU_SUSFS Kconfig symbols to enable.
       The SUSFS sources are in the tree but nothing declares its options, so
       the feature would silently compile out and you would ship a kernel that
       looks patched but hides nothing. Check that the KernelSU-side patch
       applied, or pick a variant that bundles SUSFS."
	fi

	local s enabled=0
	for s in $syms; do
		case "$s" in
			# sus_su is the legacy in-kernel su backend, superseded by the
			# manager; overlayfs hiding conflicts with magic mount. Both are
			# off in the reference builds.
			KSU_SUSFS_SUS_SU | KSU_SUSFS_SUS_OVERLAYFS)
				kconf_disable "$defconfig" "CONFIG_${s}" ;;
			*)
				kconf_enable "$defconfig" "CONFIG_${s}"; enabled=$((enabled + 1)) ;;
		esac
	done
	ok "enabled ${enabled} SUSFS options discovered from Kconfig"
	debug "SUSFS symbols: $(printf '%s ' $syms)"
}

# =============================================================== path_umount

# path_umount() landed upstream in Linux 5.9. KernelSU uses it to unmount its
# own overlays before handing control to an app that is checking for root, so
# on older trees it has to be backported or module unmounting silently no-ops.
#
# The body below is upstream's, unchanged. It is inserted immediately before
# the comment that introduces the umount syscall, which puts it after
# do_umount() -- its only forward dependency -- in every tree from 4.9 to 5.4.
path_umount_apply() {
	local ns="${KERNEL_DIR}/fs/namespace.c"
	group "Backporting path_umount()"

	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version"

	if ver_ge "$kver" "5.9"; then
		info "kernel ${kver} already provides path_umount() upstream; nothing to do"
		endgroup; return 0
	fi
	[ -f "$ns" ] || die "fs/namespace.c not found"

	if grep -q '^int path_umount\|^static int path_umount' "$ns"; then
		info "path_umount() is already present in fs/namespace.c; nothing to do"
		endgroup; return 0
	fi

	local anchor='Now umount can handle mount points as well as block devices'
	grep -q "$anchor" "$ns" \
		|| die "could not find the insertion point in fs/namespace.c; patch this kernel manually"

	local snippet
	snippet=$(mktemp)
	# 'can_umount' is a separate helper upstream; guard it in case a partial
	# backport already added it.
	if ! grep -q 'static int can_umount' "$ns"; then
		cat >>"$snippet" <<'EOF'
static int can_umount(const struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);

	if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
		return -EINVAL;
	if (!may_mount())
		return -EPERM;
	if (path->dentry != path->mnt->mnt_root)
		return -EINVAL;
	if (!check_mnt(mnt))
		return -EINVAL;
	if (mnt->mnt.mnt_flags & MNT_LOCKED) /* Check optimistically */
		return -EINVAL;
	if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
		return -EPERM;
	return 0;
}

EOF
	fi
	cat >>"$snippet" <<'EOF'
int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret;

	ret = can_umount(path, flags);
	if (!ret)
		ret = do_umount(mnt, flags);

	/* we mustn't call path_put() as that would clear mnt_expiry_mark */
	dput(path->dentry);
	mntput_no_expire(mnt);
	return ret;
}

EOF

	# Insert before the line *above* the anchor comment body, i.e. at the '/*'
	# that opens it.
	local lineno
	lineno=$(grep -n "$anchor" "$ns" | head -n1 | cut -d: -f1)
	# Walk back to the opening '/*' of that comment block.
	local start=$lineno
	while [ "$start" -gt 1 ] && ! sed -n "${start}p" "$ns" | grep -q '/\*'; do
		start=$((start - 1))
	done

	local tmp
	tmp=$(mktemp)
	head -n "$((start - 1))" "$ns" >"$tmp"
	cat "$snippet" >>"$tmp"
	tail -n "+${start}" "$ns" >>"$tmp"
	mv "$tmp" "$ns"
	rm -f "$snippet"

	grep -q '^int path_umount' "$ns" || die "path_umount() insertion failed"
	ok "path_umount() backported into fs/namespace.c (kernel ${kver})"
	summary "| path_umount | backported (kernel ${kver}) |"
	endgroup
}

# ============================================================== extra patches

SUKISU_PATCH_REPO=${SUKISU_PATCH_REPO:-https://github.com/ShirkNeko/SukiSU_patch.git}

# Clone the shared patch/tool repo once, on demand.
sukisu_patch_dir() {
	local dir="${WORKSPACE}/SukiSU_patch"
	if [ ! -d "$dir" ]; then
		retry 3 git clone -q --depth=1 "$SUKISU_PATCH_REPO" "$dir" \
			|| die "failed to clone ${SUKISU_PATCH_REPO}"
	fi
	printf '%s' "$dir"
}

# hide_stuff removes the most obvious KernelSU fingerprints from the build.
hide_stuff_apply() {
	group "Applying hide_stuff"
	local dir patch
	dir=$(sukisu_patch_dir)
	patch="${dir}/69_hide_stuff.patch"
	[ -f "$patch" ] || { warn "69_hide_stuff.patch not found in the patch repo; skipping"; endgroup; return 0; }
	( cd "$KERNEL_DIR" && apply_patch "$patch" 1 ) || warn "hide_stuff did not apply cleanly; continuing"
	endgroup
}

# Manual/syscall hook patches for pre-GKI trees, used when the fork expects the
# hooks to already exist in the kernel source rather than hooking via kprobes.
hooks_patch_apply() {
	local variant=${KSU_VARIANT:-none} kver
	kver=$(kernel_version "$KERNEL_DIR") || return 0

	group "Applying manual syscall hooks (kernel ${kver})"

	# ReSukiSU publishes scope-minimised hook patches keyed by kernel version.
	if [ "$variant" = "resukisu" ]; then
		local dir="${WORKSPACE}/ReSukiSU_Patches"
		[ -d "$dir" ] || retry 3 git clone -q --depth=1 \
			https://github.com/ReSukiSU/ReSukiSU_Patches.git "$dir" || true
		local p="${dir}/scope-minimized/kernel-${kver}.patch"
		if [ -f "$p" ]; then
			( cd "$KERNEL_DIR" && apply_patch "$p" 1 ) && { endgroup; return 0; }
		else
			info "ReSukiSU ships no scope-minimized patch for kernel ${kver}"
		fi
	fi

	# SukiSU's patch repo carries per-version hook patches too.
	if [ "$variant" = "sukisu-ultra" ]; then
		local dir p
		dir=$(sukisu_patch_dir)
		for p in "${dir}/${kver}/"*hook*.patch "${dir}/hooks/syscall_hooks.patch"; do
			[ -f "$p" ] || continue
			if ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ); then endgroup; return 0; fi
		done
	fi

	# Fall back to the in-repo sed script, which is what this action shipped
	# historically and still works for the 4.9-5.4 KernelSU 0.9.x hook API.
	info "falling back to the bundled legacy hook script"
	( cd "$KERNEL_DIR" && bash "${REPO_ROOT}/patches/legacy_ksu_hooks.sh" )
	endgroup
}

# The current SukiSU builtin tree still assumes a few helpers introduced after
# Linux 4.14. Keep these source-level fixes scoped to the legacy non-GKI build
# instead of weakening warnings for the whole kernel.
sukisu_414_compat_apply() {
	[ "${KSU_VARIANT:-none}" = "sukisu-ultra" ] || return 0
	local kver ksu_dir
	kver=$(kernel_version "$KERNEL_DIR") || return 0
	[ "$kver" = "4.14" ] || return 0
	ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}/kernel"
	[ -d "$ksu_dir" ] || die "SukiSU kernel directory missing: ${ksu_dir}"

	group "Applying SukiSU Linux 4.14 compatibility fixes"
	python3 - "$ksu_dir" "$KERNEL_DIR" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
kernel_root = Path(sys.argv[2])

allowlist = root / "policy" / "allowlist.c"
text = allowlist.read_text()
text = text.replace("        fallthrough;", "        /* fall through */")
allowlist.write_text(text)

ksud = root / "runtime" / "ksud.c"
lines = ksud.read_text().splitlines()
fixed = []
calls = {
    "ksu_selinux_hide_handle_post_fs_data();",
    "ksu_selinux_hide_handle_second_stage();",
}
for line in lines:
    if line.strip() in calls:
        fixed.extend([
            "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)",
            line,
            "#endif",
        ])
    else:
        fixed.append(line)
ksud.write_text("\n".join(fixed) + "\n")

event = root / "sulog" / "event.c"
text = event.read_text()
text = text.replace(
    "#define USER_ARG_NULL user_arg_null_ptr()",
    "#define USER_ARG_NULL (*user_arg_null_ptr())",
)
event.write_text(text)

# The builtin branch installs the manager's driver fd with O_CLOEXEC.  Every
# ksud child therefore requests a fresh fd through the reboot syscall before
# issuing ioctls.  The generic 4.14 manual-hook patch predates that UAPI and
# does not wire ksu_handle_sys_reboot(), leaving ksud with fd=-1 (EBADF).
#
# Do not guard this with CONFIG_KSU_MANUAL_HOOK: the builtin branch does not
# declare that Kconfig symbol.  This compatibility function only runs for the
# explicitly selected SukiSU 4.14 non-GKI build, where CONFIG_KSU is the
# correct guard for the source-level manual hook.
reboot = kernel_root / "kernel" / "reboot.c"
text = reboot.read_text()
declaration = """#ifdef CONFIG_KSU
extern int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd,
                                 void __user **arg);
#endif
"""
if "extern int ksu_handle_sys_reboot" not in text:
    anchor = "static DEFINE_MUTEX(reboot_mutex);\n"
    if anchor not in text:
        raise SystemExit("SukiSU 4.14: reboot mutex anchor not found")
    text = text.replace(anchor, anchor + "\n" + declaration, 1)

call = "\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);"
if call not in text:
    syscall = text.find("SYSCALL_DEFINE4(reboot")
    if syscall < 0:
        raise SystemExit("SukiSU 4.14: reboot syscall not found")
    before, body = text[:syscall], text[syscall:]
    anchor = "\tint ret = 0;\n"
    if anchor not in body:
        raise SystemExit("SukiSU 4.14: reboot syscall body anchor not found")
    hook = """
#ifdef CONFIG_KSU
	ksu_handle_sys_reboot(magic1, magic2, cmd, &arg);
#endif
"""
    body = body.replace(anchor, anchor + hook, 1)
    text = before + body
reboot.write_text(text)
PY
	# The SukiSU 4.14 hook patch inserts can_umount() (it calls may_mount()) at a
	# point above may_mount()'s definition in this Oplus tree -> implicit decl.
	local ns="${KERNEL_DIR}/fs/namespace.c"
	if grep -q '^static int can_umount' "$ns" && ! grep -q '^static inline bool may_mount(void);' "$ns"; then
		sed -i '0,/^static int can_umount/s//static inline bool may_mount(void);\nstatic int can_umount/' "$ns"
		ok "inserted may_mount() forward declaration in fs/namespace.c"
	fi
	# This Oplus camera tree is built with -DOP_8150_ADAPT. Its
	# uapi/media/cam_defs.h then includes only cam_defs_op.h and drops struct
	# cam_dump_req_cmd, so cam_context.h implicitly declared the tag twice
	# (-Wvisibility, conflicting types for cam_context_handle_dump_dev) and
	# cam_context_utils.c cannot dereference cmd (incomplete definition).
	# Include cam_defs.h for the regular UAPI definition and, for the OEM
	# build, add the same struct layout as cam_defs.h's non-OEM branch.
	local cam_ctx="${KERNEL_DIR}/drivers/media/platform/msm/camera/cam_core/cam_context.h"
	if [ -f "$cam_ctx" ]; then
		if ! grep -q 'uapi/media/cam_defs.h' "$cam_ctx"; then
			sed -i '0,/#include "cam_hw_mgr_intf.h"/s//#include "cam_hw_mgr_intf.h"\n#include <uapi\/media\/cam_defs.h>/' "$cam_ctx"
			ok "included uapi/media/cam_defs.h in cam_context.h"
		fi
		if ! grep -q '^struct cam_dump_req_cmd {$' "$cam_ctx"; then
			python3 - "$cam_ctx" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
# Drop the forward declaration added by the previous compat iteration.
text = text.replace("struct cam_dump_req_cmd;\n", "", 1)
anchor = "/* Forward declarations */\nstruct cam_context;\n"
if anchor not in text:
    raise SystemExit("cam_context.h: forward declaration anchor not found")
definition = """\
#ifdef OP_8150_ADAPT
/*
 * OP_8150_ADAPT builds include only cam_defs_op.h from cam_defs.h, which
 * lacks this struct. Keep the layout from cam_defs.h's non-OEM branch so
 * cam_context_utils.c can dereference the dump command.
 */
struct cam_dump_req_cmd {
\tint64_t issue_req_id;
\tint32_t session_handle;
\tint32_t link_hdl;
\tint32_t dev_handle;
\tint32_t error_type;
\tuint32_t buf_handle;
\tint32_t offset;
\tuint32_t reserved;
};
#endif
"""
text = text.replace(anchor, anchor + definition, 1)
path.write_text(text)
PY
			grep -q '^struct cam_dump_req_cmd {$' "$cam_ctx" \
				|| die "cam_context.h: cam_dump_req_cmd definition not inserted"
			ok "defined struct cam_dump_req_cmd for the OP_8150_ADAPT build in cam_context.h"
		fi
	fi
	# Oplus charger headers assume the AOSP source-tree layout, e.g.
	#   ../../../../kernel/msm-4.14/drivers/power/supply/qcom/storm-watch.h
	# from drivers/power/oplus/charger_ic/. This standalone kernel tree has
	# no kernel/msm-4.14/ layer. The headers actually live in
	# drivers/power/supply/qcom, so rewrite to the real relative path.
	local charger_dir="${KERNEL_DIR}/drivers/power/oplus/charger_ic"
	if [ -d "$charger_dir" ]; then
		local changed=0 cf
		for cf in "$charger_dir"/*.c "$charger_dir"/*.h; do
			[ -f "$cf" ] || continue
			if grep -q 'kernel/msm-4\.14/drivers/power/supply/qcom/' "$cf"; then
				sed -i 's#\.\./\.\./\.\./\.\./kernel/msm-4\.14/drivers/power/supply/qcom/#../../supply/qcom/#g' "$cf"
				changed=$((changed + 1))
			fi
		done
		[ "$changed" -eq 0 ] || ok "rewrote AOSP-layout charger includes in ${changed} file(s)"
	fi
	# arm64 needs relative module CRCs: the absolute 32-bit relocation for
	# __crc_* trips ld.lld (R_AARCH64_ABS32 ... recompile with -fPIC).
	# MODULE_REL_CRCS is a hidden bool, so a defconfig entry is ignored;
	# select it from the ARM64 symbol like other architectures do.
	local arm64k="${KERNEL_DIR}/arch/arm64/Kconfig"
	if [ -f "$arm64k" ] && ! grep -q 'select MODULE_REL_CRCS' "$arm64k"; then
		sed -i '0,/^config ARM64$/s//config ARM64\n\tselect MODULE_REL_CRCS if MODVERSIONS/' "$arm64k"
		ok "selected MODULE_REL_CRCS for arm64"
	fi
	# kallsyms: record_relative_base() runs before optimize_token_table(),
	# which drops invalid symbols via symbol_valid(). A low-address symbol
	# that is dropped later (e.g. __crc_* / __efistub_*) can therefore pin
	# relative_base near zero and make every real address overflow the
	# 32-bit relative table ("relative symbol value ... out of range").
	# Recompute the base after invalid symbols have been filtered out.
	local kallsyms_c="${KERNEL_DIR}/scripts/kallsyms.c"
	if [ -f "$kallsyms_c" ] && grep -qE '^[[:space:]]*record_relative_base\(\);$' "$kallsyms_c"; then
		if python3 - "$kallsyms_c" <<'PY'
from pathlib import Path
import sys

p = Path(sys.argv[1])
t = p.read_text()
old = "\tif (base_relative)\n\t\trecord_relative_base();\n\tsort_symbols();\n\toptimize_token_table();\n\twrite_src();\n"
new = "\tsort_symbols();\n\toptimize_token_table();\n\tif (base_relative)\n\t\trecord_relative_base();\n\twrite_src();\n"
if old not in t:
    raise SystemExit(1)
p.write_text(t.replace(old, new, 1))
PY
		then
			ok "moved kallsyms record_relative_base() after symbol filtering"
		else
			warn "kallsyms record_relative_base() anchor not found; left unchanged"
		fi
	fi
	# This arm64 4.14 tree still fails at kallsyms time with
	#   "relative symbol value 0xffffff8008080000 out of range in relative mode"
	# (the 32-bit relative base is pinned far below _text). Use the 64-bit
	# absolute address table for arm64 instead. KALLSYMS_BASE_RELATIVE is a
	# hidden bool defaulting to y for every !IA64 && !TILE64, so flip that
	# default for ARM64 only.
	local initk="${KERNEL_DIR}/init/Kconfig"
	if [ -f "$initk" ] && grep -qE '^[[:space:]]*default !IA64 && !\(TILE && 64BIT\)$' "$initk"; then
		sed -i 's/^\([[:space:]]*\)default !IA64 && !(TILE && 64BIT)$/\1default !IA64 \&\& !(TILE \&\& 64BIT) \&\& !ARM64/' "$initk"
		ok "disabled KALLSYMS_BASE_RELATIVE default for arm64"
	fi
	# genksyms cannot generate a CRC for gsi_write_channel_scratch()'s
	# signature (modpost: "version generation failed" -> undefined
	# __crc_gsi_write_channel_scratch breaks vmlinux with MODVERSIONS=y).
	# No vendor module on the device references this symbol, so just stop
	# exporting it (the in-tree callers are unaffected).
	local gsic="${KERNEL_DIR}/drivers/platform/msm/gsi/gsi.c"
	if [ -f "$gsic" ] && grep -q '^EXPORT_SYMBOL(gsi_write_channel_scratch);$' "$gsic"; then
		sed -i '/^EXPORT_SYMBOL(gsi_write_channel_scratch);$/d' "$gsic"
		ok "dropped EXPORT_SYMBOL(gsi_write_channel_scratch) (genksyms cannot version it)"
	fi
	# The stock vendor modules carry "modversions" in their vermagic, but we
	# build with CONFIG_MODVERSIONS=n (genksyms cannot version the gsi
	# channel_scratch exports). With MODVERSIONS=n the CRC check is skipped;
	# only the vermagic token differs, so emit it unconditionally to let
	# check_modinfo() accept the vendor modules.
	local vmagic="${KERNEL_DIR}/include/linux/vermagic.h"
	if [ -f "$vmagic" ] && grep -q '^#define MODULE_VERMAGIC_MODVERSIONS ""$' "$vmagic"; then
		sed -i 's/^#define MODULE_VERMAGIC_MODVERSIONS ""$/#define MODULE_VERMAGIC_MODVERSIONS "modversions "/' "$vmagic"
		ok "spoofed modversions in vermagic (CONFIG_MODVERSIONS=n, vendor modules)"
	fi
	ok "SukiSU Linux 4.14 compatibility fixes applied"
	endgroup
}

# ======================================================================== KPM

# SukiSU-Ultra's Kernel Patch Module support needs a post-link step: the
# patch_linux tool rewrites the built Image and emits oImage.
kpm_patch_image() {
	local image=$1
	group "Applying KPM (patch_linux)"
	local dir tool
	dir=$(sukisu_patch_dir)
	tool="${dir}/kpm/patch_linux"
	[ -f "$tool" ] || die "kpm/patch_linux not found in ${SUKISU_PATCH_REPO}"
	chmod +x "$tool"
	( cd "$(dirname "$image")" && "$tool" "$(basename "$image")" ) \
		|| die "patch_linux failed"
	local out
	out="$(dirname "$image")/oImage"
	[ -f "$out" ] || die "patch_linux did not produce oImage"
	mv -f "$out" "$image"
	ok "KPM applied to $(basename "$image")"
	summary "| KPM | applied |"
	endgroup
}

# --------------------------------------------------------------------- main ---

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		susfs)        susfs_apply ;;
		path_umount)  path_umount_apply ;;
		hide_stuff)   hide_stuff_apply ;;
		hooks)        hooks_patch_apply ;;
		kpm)          kpm_patch_image "$2" ;;
		all)
			# Order matters and this is the tested one (4.19 + SukiSU builtin
			# + SUSFS 1.5.5, no rejects):
			#   path_umount and the hook patches both key off textual anchors
			#   in files that SUSFS later rewrites, so they go first.
			if is_true "${ENABLE_PATH_UMOUNT:-false}"; then path_umount_apply; fi

			# Driven by the *resolved* hook mode, not the raw setting, so that
			# KSU_HOOK_MODE=auto on a pre-GKI kernel still gets its hooks
			# patched in rather than only getting the Kconfig symbol set.
			if [ "${KSU_VARIANT:-none}" != "none" ] &&
			   [ "${KSU_HOOK_MODE_RESOLVED:-}" = "manual" ]; then
				hooks_patch_apply
			fi
			sukisu_414_compat_apply

			if is_true "${ENABLE_SUSFS:-false}";      then susfs_apply;      fi
			if is_true "${ENABLE_HIDE_STUFF:-false}"; then hide_stuff_apply; fi
			;;
		*) die "unknown patch step '$1'" ;;
	esac
fi
