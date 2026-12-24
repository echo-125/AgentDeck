#!/usr/bin/env bash
# Deploy the AgentDeck v1 app + Home-key tweak to an iOS 6 device and verify
# the reload.
#
# Usage: bash scripts/deploy-step1.sh [--clean-legacy-poc]
#
# Environment:
#   DEVICE_IP (or DEVICE)  target address (default 192.168.1.101)
#   DEVICE_USER            ssh user (default root)
#   DEVICE_PORT            ssh port (default 22)
#   DEVICE_PASS            optional ssh password. When set, sshpass -e is used
#                          (the password travels in SSHPASS, never in argv).
#                          When unset, ssh uses keys/agent/interactive auth.
#   DEVICE_PROFILE         modern (default) or ios6-legacy. The legacy profile
#                          adds the old Kex/HostKey/Pubkey algorithms and
#                          `scp -O` needed by iOS 6 sshd. Host key checking stays
#                          strict in BOTH profiles: put the device key in
#                          known_hosts first and verify its fingerprint.
#   CLEAN_LEGACY_POC=1     opt-in (or --clean-legacy-poc) removal of the exact
#                          archived PoC package names before installing v1.
#                          The active v1 packages (com.he2000.agentdeck and
#                          com.he2000.agentdeck.tweak) are never removed.
#   REMOTE_DIR             upload directory on the device (default /var/mobile/)
#   EVIDENCE_DIR           evidence output dir (default <repo>/.evidence/step1);
#                          created on demand.
set -uo pipefail

usage() {
	cat <<'EOF'
Usage: bash scripts/deploy-step1.sh [--clean-legacy-poc]

Deploys packages/com.he2000.agentdeck_*.deb and
packages/com.he2000.agentdeck.tweak_*.deb to an iOS 6 device, relaunches
SpringBoard and the app, and collects logs + screenshots under .evidence/step1.

Options:
  --clean-legacy-poc   Opt in to removing the archived VoiceMic PoC packages
                       (exact names only). Never removes the v1 Tweak.

Environment: DEVICE_IP (or DEVICE), DEVICE_USER, DEVICE_PORT, DEVICE_PASS,
DEVICE_PROFILE=modern|ios6-legacy, CLEAN_LEGACY_POC=1, REMOTE_DIR, EVIDENCE_DIR.
See the header of this script for details.
EOF
}

CLEAN_LEGACY_POC="${CLEAN_LEGACY_POC:-0}"
while [[ $# -gt 0 ]]; do
	case "$1" in
		--clean-legacy-poc)
			CLEAN_LEGACY_POC=1
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "deploy-step1.sh: unknown argument: $1" >&2
			usage >&2
			exit 2
			;;
	esac
	shift
done

if [[ "$CLEAN_LEGACY_POC" != "0" && "$CLEAN_LEGACY_POC" != "1" ]]; then
	echo "deploy-step1.sh: CLEAN_LEGACY_POC must be 0 or 1 (got '$CLEAN_LEGACY_POC')" >&2
	exit 2
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEVICE_IP="${DEVICE_IP:-${DEVICE:-192.168.1.101}}"
DEVICE_USER="${DEVICE_USER:-root}"
DEVICE_PORT="${DEVICE_PORT:-22}"
DEVICE_PASS="${DEVICE_PASS:-}"
REMOTE_DIR="${REMOTE_DIR:-/var/mobile/}"
REMOTE_DIR="${REMOTE_DIR%/}/"
EVIDENCE_DIR="${EVIDENCE_DIR:-$REPO/.evidence/step1}"

[[ -n "$DEVICE_IP" && -n "$DEVICE_USER" ]] || { echo "deploy-step1.sh: DEVICE_IP/DEVICE_USER must not be empty" >&2; exit 2; }
[[ "$DEVICE_PORT" =~ ^[0-9]+$ ]] || { echo "deploy-step1.sh: DEVICE_PORT must be numeric (got '$DEVICE_PORT')" >&2; exit 2; }
[[ "$REMOTE_DIR" =~ ^[A-Za-z0-9._/+-]+$ ]] || { echo "deploy-step1.sh: REMOTE_DIR contains unsupported characters: $REMOTE_DIR" >&2; exit 2; }

DEVICE_PROFILE="${DEVICE_PROFILE:-modern}"
case "$DEVICE_PROFILE" in
	modern)
		PROFILE_KIND=modern
		;;
	ios6-legacy|legacy)
		PROFILE_KIND=legacy
		;;
	*)
		echo "deploy-step1.sh: unknown DEVICE_PROFILE '$DEVICE_PROFILE' (use modern or ios6-legacy)" >&2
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
		echo "deploy-step1.sh: DEVICE_PASS is set but sshpass is not installed; install sshpass or use SSH keys" >&2
		exit 2
	}
	export SSHPASS="$DEVICE_PASS"
	RUN_PREFIX=(sshpass -e)
fi

DEVICE_TARGET="$DEVICE_USER@$DEVICE_IP"
R() { "${RUN_PREFIX[@]}" ssh "${SSH_OPTS[@]}" "$DEVICE_TARGET" "$@"; }
P() { "${RUN_PREFIX[@]}" scp "${SCP_OPTS[@]}" "$@" "$DEVICE_TARGET:$REMOTE_DIR"; }
F() { "${RUN_PREFIX[@]}" scp "${SCP_OPTS[@]}" "$DEVICE_TARGET:$1" "$2"; }
section() { echo; echo "=== $* ==="; }

if ! mkdir -p -- "$EVIDENCE_DIR"; then
	echo "deploy-step1.sh: cannot create evidence directory: $EVIDENCE_DIR" >&2
	exit 2
fi

shopt -s nullglob
app_debs=("$REPO"/packages/com.he2000.agentdeck_*.deb)
tweak_debs=("$REPO"/packages/com.he2000.agentdeck.tweak_*.deb)
shopt -u nullglob
if [[ ${#app_debs[@]} -eq 0 || ${#tweak_debs[@]} -eq 0 ]]; then
	echo "missing v1 debs; build first:" >&2
	echo "  (cd ios6-app && make package FINALPACKAGE=1)" >&2
	echo "  (cd ios6-tweak && make package FINALPACKAGE=1)" >&2
	exit 1
fi
APP_DEB=$(ls -t -- "${app_debs[@]}" | head -n 1)
TWEAK_DEB=$(ls -t -- "${tweak_debs[@]}" | head -n 1)
[[ -n "$APP_DEB" && -f "$APP_DEB" && -n "$TWEAK_DEB" && -f "$TWEAK_DEB" ]] || { echo "missing v1 debs; build first" >&2; exit 1; }
APP_NAME="$(basename "$APP_DEB")"
TWEAK_NAME="$(basename "$TWEAK_DEB")"
for name in "$APP_NAME" "$TWEAK_NAME"; do
	[[ "$name" =~ ^[A-Za-z0-9._+-]+$ ]] || { echo "deploy-step1.sh: unexpected package filename: $name" >&2; exit 1; }
done
APP_REMOTE="$REMOTE_DIR$APP_NAME"
TWEAK_REMOTE="$REMOTE_DIR$TWEAK_NAME"

section "Device probe"
if ! R "uname -a" | tee "$EVIDENCE_DIR/device-probe.txt"; then
	echo "device unreachable" >&2
	exit 3
fi

section "Crash baseline"
BEFORE=$(R "ls /var/mobile/Library/Logs/CrashReporter/" 2>/dev/null) || BEFORE=""
printf "%s\n" "$BEFORE" > "$EVIDENCE_DIR/crash-before.txt"
echo "  baseline files: $(printf "%s\n" "$BEFORE" | grep -c . || true)"

if [[ "$CLEAN_LEGACY_POC" == "1" ]]; then
	section "Remove archived PoC packages (opt-in)"
	# Exact archived PoC package names only. NEVER add com.he2000.agentdeck or
	# com.he2000.agentdeck.tweak here: those are the active v1 packages.
	LEGACY_POC_PACKAGES=(
		com.he2000.voicemic.tweak
		com.he2000.voicemic.cli
		com.he2000.voicemic
		com.he2000.agentdeck.step1probe
	)
	for pkg in "${LEGACY_POC_PACKAGES[@]}"; do
		if R "dpkg -s '$pkg' >/dev/null 2>&1"; then
			echo "  removing $pkg"
			if ! R "dpkg -r '$pkg' 2>&1"; then
				echo "  WARN: dpkg -r $pkg failed" >&2
			fi
		else
			echo "  not installed: $pkg"
		fi
	done
else
	echo
	echo "Legacy PoC cleanup skipped (opt in with --clean-legacy-poc or CLEAN_LEGACY_POC=1)."
fi

section "Upload + install"
if ! P "$APP_DEB" "$TWEAK_DEB"; then
	echo "upload failed" >&2
	exit 1
fi
if ! R "dpkg -i '$APP_REMOTE' '$TWEAK_REMOTE' 2>&1" > "$EVIDENCE_DIR/install.log" 2>&1; then
	cat "$EVIDENCE_DIR/install.log" >&2
	exit 1
fi
grep -E "Setting up|Unpacking|error|Errors" "$EVIDENCE_DIR/install.log" | sed "s/^/  /" || true

# The v1 Tweak must survive the deploy. Check both active packages explicitly.
for pkg in com.he2000.agentdeck com.he2000.agentdeck.tweak; do
	if ! R "dpkg -s '$pkg' >/dev/null 2>&1"; then
		echo "ERROR: $pkg is not installed after dpkg -i" >&2
		exit 1
	fi
done

section "Clean icon caches + uicache"
R "rm -rf /var/mobile/Library/Caches/com.apple.IconsCache /var/mobile/Library/Caches/com.apple.springboard /var/mobile/Library/Caches/com.apple.UIStatusBar" || true
R "su mobile -c /usr/bin/uicache >/dev/null 2>&1 || /usr/bin/uicache >/dev/null 2>&1" || true

section "Clear old logs + sbreload"
R "rm -f /var/mobile/agentdeck_screenshot.png /var/mobile/agentdeck_tweak.log /var/mobile/agentdeck_app.log" || true
OLD=$(R "launchctl list" 2>/dev/null | grep -i springboard | sed "s/[[:space:]].*//" | tr -d "[:space:]") || OLD=""
echo "  old PID: ${OLD:-unknown}"
R "sbreload >/dev/null 2>&1 || killall -9 SpringBoard" || true
NEW=""
for i in $(seq 1 40); do
	sleep 1
	NEW=$(R "launchctl list" 2>/dev/null | grep -i springboard | sed "s/[[:space:]].*//" | tr -d "[:space:]") || NEW=""
	if [[ "$NEW" =~ ^[0-9]+$ && "$NEW" != "$OLD" ]]; then break; fi
	NEW=""
done
if [[ -n "$NEW" && "$NEW" != "$OLD" ]]; then echo "  new PID: $NEW"; else echo "  WARN: PID did not change (${NEW:-empty})"; fi

section "Install layout assertions"
R "ls -ld /var/mobile/LegacyApps/AgentDeck.app /Applications/AgentDeck.app; ls -la /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist" | sed "s/^/  /" || true
if ! R "test -x /var/mobile/LegacyApps/AgentDeck.app/AgentDeck && test -f /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib && test -f /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist"; then
	echo "ERROR: installed files missing (app binary or tweak dylib/plist)" >&2
	exit 1
fi

section "Launch app"
R "su mobile -c '/usr/bin/uiopen agentdeck://' >/dev/null 2>&1 || /usr/bin/uiopen agentdeck:// >/dev/null 2>&1" || true
APP_PID=""
for i in $(seq 1 20); do
	sleep 1
	APP_PID=$(R "launchctl list" 2>/dev/null | grep -E 'UIKitApplication:com\.he2000\.agentdeck(\[|$)' | sed 's/[[:space:]].*//' | tr -d '[:space:]') || APP_PID=""
	[[ -n "$APP_PID" ]] && break
done
echo "  app PID: ${APP_PID:-unknown}"
sleep 4
# The app also takes a screenshot 2 s after launch; the deep link is a fallback
# for the retry loop below.
R "su mobile -c '/usr/bin/uiopen agentdeck://capture' >/dev/null 2>&1 || /usr/bin/uiopen agentdeck://capture >/dev/null 2>&1" || true
sleep 2

section "Fetch screenshot + logs"
for i in 1 2 3; do
	if F "/var/mobile/agentdeck_screenshot.png" "$EVIDENCE_DIR/device-step1.png" 2>/dev/null; then break; fi
	sleep 2
	R "su mobile -c '/usr/bin/uiopen agentdeck://capture' >/dev/null 2>&1 || /usr/bin/uiopen agentdeck://capture >/dev/null 2>&1" || true
done
[[ -f "$EVIDENCE_DIR/device-step1.png" ]] || echo "  WARN: screenshot not fetched"
R "cat /var/mobile/agentdeck_tweak.log 2>/dev/null" > "$EVIDENCE_DIR/tweak.log" 2>&1 || true
R "cat /var/mobile/agentdeck_app.log 2>/dev/null" > "$EVIDENCE_DIR/app.log" 2>&1 || true

section "Crash delta + safe mode"
AFTER=$(R "ls /var/mobile/Library/Logs/CrashReporter/" 2>/dev/null) || AFTER=""
printf "%s\n" "$AFTER" > "$EVIDENCE_DIR/crash-after.txt"
DELTA=$(comm -13 <(printf "%s\n" "$BEFORE" | sort) <(printf "%s\n" "$AFTER" | sort) | grep -E "SpringBoard|AgentDeck" || true)
if [[ -z "$DELTA" ]]; then echo "  zero new SpringBoard/AgentDeck crashes"; else echo "  NEW CRASHES:"; printf "%s\n" "$DELTA" | sed "s/^/    /"; fi
R "ls -la /var/mobile/Library/Logs/CrashReporter/LatestCrash-SpringBoard.plist 2>/dev/null" | sed "s/^/  /" || true

section "Package status"
R "dpkg-query -W -f='\${Package} \${Version} \${Status}\n' com.he2000.agentdeck com.he2000.agentdeck.tweak 2>&1" | sed "s/^/  /" || true

echo
echo "Deployment finished. App screenshot: $EVIDENCE_DIR/device-step1.png"
