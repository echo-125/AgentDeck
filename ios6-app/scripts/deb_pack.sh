#!/usr/bin/env bash
# DrvFS permission workaround for Theos packaging: normalise modes inside fakeroot.
set -euo pipefail

if [[ -z "${THEOS:-}" || ! -d "$THEOS" ]]; then
	echo "deb_pack.sh: THEOS missing" >&2
	exit 1
fi
DMPL="$THEOS/vendor/dm.pl/dm.pl"
[[ -f "$DMPL" ]] || { echo "deb_pack.sh: missing $DMPL" >&2; exit 1; }

args=("$@")
staging=""
for ((i = 0; i < ${#args[@]}; i++)); do
	if [[ "${args[$i]}" == "-b" && $((i + 1)) -lt ${#args[@]} ]]; then
		staging="${args[$((i + 1))]}"
		break
	fi
done
[[ -n "$staging" && -d "$staging" ]] || { echo "deb_pack.sh: staging dir not found" >&2; exit 1; }

mkdir -p "$(dirname "${args[${#args[@]}-1]}")"

exec fakeroot -- bash -c '
	set -euo pipefail
	dmpl="$1"; staging="$2"; shift 2
	find "$staging" -type d -exec chmod 0755 {} +
	find "$staging" -type f -exec chmod 0644 {} +
	for script in postinst preinst prerm postrm; do
		if [[ -f "$staging/DEBIAN/$script" ]]; then
			chmod 0755 "$staging/DEBIAN/$script"
			# A CRLF maintainer script is fatal: the device's /bin/sh reads the
			# trailing CR as part of the last argument, so xit 0 becomes
			# xit 0\r and dpkg aborts the install.
			sed -i 's/\r$//' "$staging/DEBIAN/$script"
		fi
	done
	for root in "$staging/var/mobile/LegacyApps" "$staging/Applications"; do
		[[ -d "$root" ]] || continue
		for app in "$root"/*.app; do
			[[ -d "$app" ]] || continue
			exe="$app/$(basename "$app" .app)"
			[[ -f "$exe" ]] && chmod 0755 "$exe"
			for dylib in "$app"/*.dylib; do
				[[ -f "$dylib" ]] && chmod 0755 "$dylib"
			done
		done
	done
	for lib in "$staging/Library/MobileSubstrate/DynamicLibraries"/*.dylib; do
		[[ -f "$lib" ]] && chmod 0755 "$lib"
	done
	exec "$dmpl" "$@"
' _ "$DMPL" "$staging" "$@"
