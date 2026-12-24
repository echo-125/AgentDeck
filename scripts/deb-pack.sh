#!/usr/bin/env bash
# Shared implementation for ios6-app/scripts/deb_pack.sh and
# ios6-tweak/scripts/deb_pack.sh (selected through _THEOS_PLATFORM_DPKG_DEB).
#
# Theos invokes the per-package wrapper as ./scripts/deb_pack.sh with the
# working directory set to ios6-app/ or ios6-tweak/. Each wrapper resolves this
# file relative to its own location and calls deb_pack_main, so the two
# packages cannot drift apart again.
#
# Why the wrapper exists: on DrvFS a fresh Theos staging tree gets modes that
# make dpkg-deb either drop the executable bits or reject the layout, so we
# normalise modes inside fakeroot before handing the original arguments to
# Theos's dm.pl.
#
# Nothing here is passed through `bash -c '...'`: all paths travel as argv, so
# quotes in comments or names can no longer terminate an outer single-quoted
# program. Keep this file LF-only and free of control bytes.
set -euo pipefail

deb_pack_inner() {
	local dmpl="$1" staging="$2"
	shift 2

	[[ -f "$dmpl" ]] || { echo "deb_pack.sh: missing dm.pl: $dmpl" >&2; exit 1; }

	find "$staging" -type d -exec chmod 0755 {} +
	find "$staging" -type f -exec chmod 0644 {} +

	local script
	for script in preinst postinst prerm postrm; do
		if [[ -f "$staging/DEBIAN/$script" ]]; then
			chmod 0755 "$staging/DEBIAN/$script"
			# A CRLF maintainer script is fatal: the device /bin/sh reads the
			# trailing CR as part of the last argument, so `exit 0` becomes
			# `exit 0\r` and dpkg aborts the install.
			sed -i 's/\r$//' "$staging/DEBIAN/$script"
		fi
	done

	local root app exe dylib lib
	for root in "$staging/var/mobile/LegacyApps" "$staging/Applications"; do
		[[ -d "$root" ]] || continue
		for app in "$root"/*.app; do
			[[ -d "$app" ]] || continue
			exe="$app/$(basename "$app" .app)"
			if [[ -f "$exe" ]]; then
				chmod 0755 "$exe"
			fi
			for dylib in "$app"/*.dylib; do
				if [[ -f "$dylib" ]]; then
					chmod 0755 "$dylib"
				fi
			done
		done
	done

	for lib in "$staging/Library/MobileSubstrate/DynamicLibraries"/*.dylib; do
		if [[ -f "$lib" ]]; then
			chmod 0755 "$lib"
		fi
	done

	exec "$dmpl" "$@"
}

deb_pack_main() {
	local self="$1"
	shift

	local theos="${THEOS:-}"
	if [[ -z "$theos" || ! -d "$theos" ]]; then
		echo "deb_pack.sh: THEOS missing or not a directory" >&2
		exit 1
	fi

	local dmpl="$theos/vendor/dm.pl/dm.pl"
	[[ -f "$dmpl" ]] || { echo "deb_pack.sh: missing $dmpl" >&2; exit 1; }

	if [[ $# -eq 0 ]]; then
		echo "deb_pack.sh: no arguments (expected dpkg-deb arguments, e.g. -b <staging> <deb>)" >&2
		exit 1
	fi

	local args=("$@")
	local staging="" i
	for ((i = 0; i < ${#args[@]}; i++)); do
		if [[ "${args[$i]}" == "-b" && $((i + 1)) -lt ${#args[@]} ]]; then
			staging="${args[$((i + 1))]}"
			break
		fi
	done
	[[ -n "$staging" && -d "$staging" ]] || {
		echo "deb_pack.sh: staging dir not found (expected -b <dir>)" >&2
		exit 1
	}

	local output="${args[${#args[@]}-1]}"
	if [[ -z "$output" || "$output" == "$staging" || "$output" == "-b" ]]; then
		echo "deb_pack.sh: output .deb path missing" >&2
		exit 1
	fi
	mkdir -p "$(dirname "$output")"

	command -v fakeroot >/dev/null 2>&1 || { echo "deb_pack.sh: fakeroot not found" >&2; exit 1; }

	local bash_bin="${BASH:-bash}"
	# All paths are passed as argv to a fresh bash process; no nested quoting.
	exec fakeroot -- "$bash_bin" "$self" --inner "$dmpl" "$staging" "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	if [[ "${1:-}" == "--inner" ]]; then
		shift
		if [[ $# -lt 2 ]]; then
			echo "deb-pack.sh: --inner requires <dm.pl> <staging> [dpkg-deb args...]" >&2
			exit 1
		fi
		deb_pack_inner "$@"
	else
		deb_pack_main "${BASH_SOURCE[0]}" "$@"
	fi
fi
