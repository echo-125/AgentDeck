#!/usr/bin/env bash
# Hot-replace the AgentDeck v1 binaries on the device.
#
# This is the iteration loop: it copies the freshly built .app and .dylib over
# the installed ones and reloads SpringBoard, WITHOUT building or installing a
# .deb. Packaging happens once, at the very end, after the device has been
# verified by hand.
#
# Usage:  bash scripts/deploy-hot.sh [app|tweak|all]
#
# Environment:
#   DEVICE_IP (or DEVICE)  target address (default 192.168.1.101)
#   DEVICE_USER            ssh user (default root)
#   DEVICE_PORT            ssh port (default 22)
#   DEVICE_PASS (or PASSWORD) optional ssh password; passed via SSHPASS to
#                          `sshpass -e`, never on the command line. When unset,
#                          ssh uses keys/agent/interactive auth.
#   DEVICE_PROFILE         modern (default) or ios6-legacy. The legacy profile
#                          adds the old Kex/HostKey/Pubkey algorithms and
#                          `scp -O` needed by iOS 6 sshd. Host key checking stays
#                          strict in BOTH profiles.
set -euo pipefail

usage() {
	cat <<'EOF'
Usage: bash scripts/deploy-hot.sh [app|tweak|all]

Copies the built AgentDeck.app binary/Info.plist and/or AgentDeckHomeKey
dylib/filter plist to the device and reloads SpringBoard without using dpkg.

Environment: DEVICE_IP (or DEVICE), DEVICE_USER, DEVICE_PORT, DEVICE_PASS
(or PASSWORD), DEVICE_PROFILE=modern|ios6-legacy.
EOF
}

WHAT="${1:-all}"
case "$WHAT" in
	app|tweak|all)
		;;
	-h|--help)
		usage
		exit 0
		;;
	*)
		echo "deploy-hot.sh: unknown target '$WHAT' (expected app, tweak or all)" >&2
		usage >&2
		exit 2
		;;
esac
if [[ $# -gt 1 ]]; then
	echo "deploy-hot.sh: too many arguments" >&2
	usage >&2
	exit 2
fi

DEVICE_IP="${DEVICE_IP:-${DEVICE:-192.168.1.101}}"
DEVICE_USER="${DEVICE_USER:-root}"
DEVICE_PORT="${DEVICE_PORT:-22}"
DEVICE_PASS="${DEVICE_PASS:-${PASSWORD:-}}"

[[ -n "$DEVICE_IP" && -n "$DEVICE_USER" ]] || { echo "deploy-hot.sh: DEVICE_IP/DEVICE_USER must not be empty" >&2; exit 2; }
[[ "$DEVICE_PORT" =~ ^[0-9]+$ ]] || { echo "deploy-hot.sh: DEVICE_PORT must be numeric (got '$DEVICE_PORT')" >&2; exit 2; }

DEVICE_PROFILE="${DEVICE_PROFILE:-modern}"
case "$DEVICE_PROFILE" in
	modern)
		PROFILE_KIND=modern
		;;
	ios6-legacy|legacy)
		PROFILE_KIND=legacy
		;;
	*)
		echo "deploy-hot.sh: unknown DEVICE_PROFILE '$DEVICE_PROFILE' (use modern or ios6-legacy)" >&2
		exit 2
		;;
esac

# Host key checking stays strict in every profile. DEVICE_PROFILE only selects
# the legacy algorithms / legacy SCP protocol that old iOS 6 sshd requires.
SSH_OPTS=(-p "$DEVICE_PORT" -o StrictHostKeyChecking=yes -o ConnectTimeout=20 -o LogLevel=ERROR)
SCP_OPTS=(-P "$DEVICE_PORT" -o StrictHostKeyChecking=yes -o ConnectTimeout=20 -o LogLevel=ERROR)
if [[ "$PROFILE_KIND" == "legacy" ]]; then
	LEGACY_OPTS=(
		-o KexAlgorithms=+diffie-hellman-group1-sha1,diffie-hellman-group14-sha1
		-o HostKeyAlgorithms=+ssh-rsa
		-o PubkeyAcceptedAlgorithms=+ssh-rsa
	)
	SSH_OPTS+=("${LEGACY_OPTS[@]}")
	SCP_OPTS+=("${LEGACY_OPTS[@]}" -O)
fi

RUN_PREFIX=()
if [[ -n "$DEVICE_PASS" ]]; then
	command -v sshpass >/dev/null 2>&1 || {
		echo "deploy-hot.sh: DEVICE_PASS/PASSWORD is set but sshpass is not installed; install sshpass or use SSH keys" >&2
		exit 2
	}
	export SSHPASS="$DEVICE_PASS"
	RUN_PREFIX=(sshpass -e)
fi

DEVICE_TARGET="$DEVICE_USER@$DEVICE_IP"
remote() { "${RUN_PREFIX[@]}" ssh "${SSH_OPTS[@]}" "$DEVICE_TARGET" "$@"; }
copy() { "${RUN_PREFIX[@]}" scp "${SCP_OPTS[@]}" "$@"; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The binary lives in the per-arch directory; Info.plist and resources are staged
# one level up in the shared bundle directory.
APP_BIN="$REPO/ios6-app/.theos/obj/debug/armv7/AgentDeck.app/AgentDeck"
APP_PLIST="$REPO/ios6-app/.theos/obj/debug/AgentDeck.app/Info.plist"
TWEAK_BIN="$REPO/ios6-tweak/.theos/obj/debug/armv7/AgentDeckHomeKey.dylib"
TWEAK_PLIST="$REPO/ios6-tweak/AgentDeckHomeKey.plist"

# Preflight every local input before touching the device, so a missing file
# cannot leave a half-replaced install behind.
if [[ "$WHAT" == "app" || "$WHAT" == "all" ]]; then
	[[ -f "$APP_BIN" ]] || { echo "missing $APP_BIN (build first)" >&2; exit 1; }
	[[ -f "$APP_PLIST" ]] || { echo "missing $APP_PLIST (build first)" >&2; exit 1; }
fi
if [[ "$WHAT" == "tweak" || "$WHAT" == "all" ]]; then
	[[ -f "$TWEAK_BIN" ]] || { echo "missing $TWEAK_BIN (build first)" >&2; exit 1; }
	[[ -f "$TWEAK_PLIST" ]] || { echo "missing $TWEAK_PLIST" >&2; exit 1; }
fi

if [[ "$WHAT" == "app" || "$WHAT" == "all" ]]; then
	echo "==> hot-replacing app"
	# Kill the running instance first: overwriting a mapped Mach-O on iOS 6
	# leaves the old image running.
	remote 'killall -9 AgentDeck 2>/dev/null || true'
	remote 'mkdir -p /var/mobile/LegacyApps/AgentDeck.app'
	copy "$APP_BIN" "$DEVICE_TARGET:/var/mobile/LegacyApps/AgentDeck.app/AgentDeck"
	copy "$APP_PLIST" "$DEVICE_TARGET:/var/mobile/LegacyApps/AgentDeck.app/Info.plist"
	remote 'chmod 0755 /var/mobile/LegacyApps/AgentDeck.app/AgentDeck;
	        chmod 0644 /var/mobile/LegacyApps/AgentDeck.app/Info.plist;
	        chown -R mobile:mobile /var/mobile/LegacyApps/AgentDeck.app'
	# Icon + symlink, per the LegacyApps rule.
	remote 'if [ -e /Applications/AgentDeck.app ] && [ ! -L /Applications/AgentDeck.app ]; then
	            rm -rf /Applications/AgentDeck.app; fi
	        ln -sfn /var/mobile/LegacyApps/AgentDeck.app /Applications/AgentDeck.app'
fi

if [[ "$WHAT" == "tweak" || "$WHAT" == "all" ]]; then
	echo "==> hot-replacing tweak"
	copy "$TWEAK_BIN" "$DEVICE_TARGET:/Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib"
	# The filter plist is what tells MobileSubstrate to inject into SpringBoard.
	# Without it the dylib is copied but never loaded.
	copy "$TWEAK_PLIST" "$DEVICE_TARGET:/Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist"
	remote 'chmod 0755 /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib;
	        chmod 0644 /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist;
	        chown root:wheel /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.*'
fi

echo "==> reloading SpringBoard"
# com.apple.springboard (lowercase) matches the filter bundle id and
# deploy-step1.sh; iOS 6 runs on a case-insensitive HFS+ volume either way.
remote 'rm -f /var/mobile/Library/Caches/com.apple.springboard/*.csstore 2>/dev/null || true
        su mobile -c /usr/bin/uicache >/dev/null 2>&1 || /usr/bin/uicache >/dev/null 2>&1 || true
        /usr/bin/sbreload >/dev/null 2>&1 || killall -9 SpringBoard >/dev/null 2>&1 || true'
sleep 8
echo "==> waiting for SpringBoard"
RUNNING=0
for i in $(seq 1 20); do
	# `ps` and `pgrep` are not installed on this device; `killall -0` is the
	# portable way to ask whether the process exists.
	if remote 'killall -0 SpringBoard 2>/dev/null'; then
		echo "SpringBoard is running"
		RUNNING=1
		break
	fi
	sleep 1
done
if [[ "$RUNNING" -ne 1 ]]; then
	echo "ERROR: SpringBoard did not come back after respring" >&2
	exit 1
fi

echo "==> verifying the tweak actually loaded"
remote 'cat /var/mobile/agentdeck_tweak.log 2>/dev/null' || true

echo "==> launching app"
# uiopen is the iOS 6 LaunchServices launcher; `open` does not exist there.
remote 'su mobile -c "/usr/bin/uiopen agentdeck://" >/dev/null 2>&1 || /usr/bin/uiopen agentdeck:// >/dev/null 2>&1 || true'
sleep 3
echo "done"
