#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Build and run the x86 state probe inside a Linux x86-64 guest.
# Records (JSON Lines) go to stdout or --output; messages go to stderr.

set -euo pipefail

schema=stealthvm.x86-state-probe/1
module=x86_state_probe
proc_file=/proc/$module
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
user_bin=$here/x86_state_probe_user
PATH=$PATH:/usr/sbin:/sbin	# insmod and rmmod are often missing from a su PATH

cpu=0
output=
kdir=
build=1
want_kernel=1
loaded=0
cleanup_status=not_loaded

usage() {
	cat <<'EOF'
Usage: run-x86-state-probe.sh [options]

  --cpu N        CPU to probe (default: 0)
  --output FILE  write the records to FILE instead of stdout
  --user-only    CPL3 records only; do not build or load the kernel module
  --no-build     use the existing binaries in tools/
  --kdir DIR     kernel build directory (default: /lib/modules/$(uname -r)/build)
  -h, --help     show this help

Exit status:
  0  all requested records were collected
  1  error; the records are missing or incomplete
  2  invalid arguments
  3  CPL3 records only; the last record says why the CPL0 ones are missing
  4  failed to unload a module loaded by this run
EOF
}

log() {
	printf 'run-x86-state-probe: %s\n' "$*" >&2
}

usage_error() {
	log "$1"
	usage >&2
	exit 2
}

cleanup() {
	if ((loaded)); then
		if ! rmmod "$module" >&2; then
			log "could not unload $module; check module use before retrying"
			return 1
		fi
		loaded=0
		cleanup_status=unloaded
	fi
}
trap 'cleanup || exit 4' EXIT

while (($#)); do
	case $1 in
	--cpu | --output | --kdir)
		(($# >= 2)) || usage_error "$1 needs a value"
		case $1 in
		--cpu) cpu=$2 ;;
		--output) output=$2 ;;
		--kdir) kdir=$2 ;;
		esac
		shift 2
		;;
	--user-only)
		want_kernel=0
		shift
		;;
	--no-build)
		build=0
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		usage_error "unknown argument: $1"
		;;
	esac
done
[[ $cpu =~ ^(0|[1-9][0-9]{0,3})$ ]] || usage_error "invalid CPU: $cpu"

if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
	log "this must run on x86-64 Linux"
	exit 1
fi
: "${kdir:=/lib/modules/$(uname -r)/build}"

if ((build)); then
	make -C "$here" user >&2 || {
		log "could not build the userspace tool"
		exit 1
	}
fi
if [[ ! -x $user_bin ]]; then
	log "$user_bin not found; run without --no-build"
	exit 1
fi

if [[ -n $output ]]; then
	umask 077 # the CPL0 records contain kernel addresses
	exec >"$output"
fi

"$user_bin" --cpu "$cpu"

# Empty means the CPL0 records can be read.
missing=
if ((!want_kernel)); then
	missing=user_only_requested
elif ((EUID != 0)); then
	missing=not_root
elif [[ -e $proc_file ]]; then
	cleanup_status=preexisting
	log "$module is already loaded: using it, and leaving it loaded"
elif ((build)) && [[ ! -d $kdir ]]; then
	missing=no_kernel_build_dir
elif ((build)) && ! make -C "$here" module KDIR="$kdir" >&2; then
	missing=module_build_failed
elif [[ ! -f $here/$module.ko ]]; then
	missing=no_module_file
elif ! insmod "$here/$module.ko" >&2; then
	missing=insmod_failed
else
	loaded=1
fi

if [[ -z $missing ]]; then
	"$user_bin" --cpu "$cpu" --read "$proc_file" || exit 1
	# A second removal by name could affect another run. Report the first
	# attempt independently of collection, including on output errors.
	cleanup || cleanup_status=failed
	trap - EXIT
fi

# Always the last record, so a file without it is from an interrupted run.
printf '{"schema":"%s","source":"runner","cpl":null,"cpu":%d,"probe":"kernel_module"' \
	"$schema" "$cpu"
printf ',"kernel_module.cleanup":"%s"' "$cleanup_status"
if [[ -z $missing ]]; then
	printf ',"kernel_module.status":"ok","kernel_module.reason":null}\n'
else
	printf ',"kernel_module.status":"unavailable","kernel_module.reason":"%s"}\n' "$missing"
	log "no CPL0 records: $missing"
fi

if [[ $cleanup_status == failed ]]; then
	exit 4
elif [[ -n $missing ]] && ((want_kernel)); then
	exit 3
fi
