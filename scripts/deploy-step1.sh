#!/usr/bin/env bash
# Deploy VoiceMic Step-1 app + tweak to the iPhone 4s and verify the reload.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IP="${DEVICE_IP:-192.168.1.101}"
PASS="${DEVICE_PASS:-alpine}"
SSH=(sshpass -p "$PASS" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 -o KexAlgorithms=+diffie-hellman-group1-sha1,diffie-hellman-group14-sha1 -o HostKeyAlgorithms=+ssh-rsa)
SCP=(sshpass -p "$PASS" scp -O -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 -o KexAlgorithms=+diffie-hellman-group1-sha1,diffie-hellman-group14-sha1 -o HostKeyAlgorithms=+ssh-rsa)
R(){ "${SSH[@]}" "root@$IP" "$@"; }
P(){ "${SCP[@]}" "$@" "root@$IP:/var/mobile/"; }
section(){ echo; echo "=== $* ==="; }

APP_DEB=$(ls -t "$REPO"/packages/com.he2000.voicemic_*.deb 2>/dev/null | head -1)
TWEAK_DEB=$(ls -t "$REPO"/packages/com.he2000.voicemic.tweak_*.deb 2>/dev/null | head -1)
CLI_DEB=$(ls -t "$REPO"/packages/com.he2000.voicemic.cli_*.deb 2>/dev/null | head -1)
[[ -n "$APP_DEB" && -n "$TWEAK_DEB" && -n "$CLI_DEB" ]] || { echo "missing debs; run build first" >&2; exit 1; }

section "Device probe"
R "uname -a" || { echo "device unreachable" >&2; exit 3; }

section "Crash baseline"
BEFORE=$(R "ls /var/mobile/Library/Logs/CrashReporter/")
printf "%s\n" "$BEFORE" > "$REPO/.evidence/step1/crash-before.txt"
echo "  baseline files: $(printf "%s\n" "$BEFORE" | grep -c .)"

section "Remove legacy v0 tweak (archived in git)"
R "dpkg -r com.he2000.agentdeck.tweak 2>&1" || true
R "rm -f /Library/MobileSubstrate/DynamicLibraries/DeckHomeTweak.dylib /Library/MobileSubstrate/DynamicLibraries/DeckHomeTweak.plist /Library/MobileSubstrate/DynamicLibraries/ADStep1Probe.dylib /Library/MobileSubstrate/DynamicLibraries/ADStep1Probe.plist" || true

section "Upload + install"
P "$APP_DEB" "$TWEAK_DEB" "$CLI_DEB"
R "dpkg -i /var/mobile/$(basename "$APP_DEB") /var/mobile/$(basename "$TWEAK_DEB") /var/mobile/$(basename "$CLI_DEB") 2>&1" > "$REPO/.evidence/step1/install.log" 2>&1 || { cat "$REPO/.evidence/step1/install.log"; exit 1; }
grep -E "Setting up|Unpacking|error|Errors" "$REPO/.evidence/step1/install.log" | sed "s/^/  /"

section "Clean icon caches + uicache"
R "rm -rf /var/mobile/Library/Caches/com.apple.IconsCache /var/mobile/Library/Caches/com.apple.springboard /var/mobile/Library/Caches/com.apple.UIStatusBar" || true
R "su mobile -c /usr/bin/uicache >/dev/null 2>&1 || /usr/bin/uicache >/dev/null 2>&1" || true

section "Clear old logs + sbreload"
R "rm -f /var/mobile/voicemic_screenshot.png /var/mobile/voicemic_tweak.log /var/mobile/voicemic_app.log" || true
OLD=$(R "launchctl list" | grep -i springboard | sed "s/[[:space:]].*//" | tr -d "[:space:]")
echo "  old PID: ${OLD:-unknown}"
R "sbreload >/dev/null 2>&1 || killall -9 SpringBoard" || true
NEW=""
for i in $(seq 1 40); do
  sleep 1
  NEW=$(R "launchctl list" 2>/dev/null | grep -i springboard | sed "s/[[:space:]].*//" | tr -d "[:space:]")
  if [[ "$NEW" =~ ^[0-9]+$ && "$NEW" != "$OLD" ]]; then break; fi
  NEW=""
done
if [[ -n "$NEW" && "$NEW" != "$OLD" ]]; then echo "  new PID: $NEW"; else echo "  WARN: PID did not change (${NEW:-empty})"; fi

section "Install layout assertions"
R "ls -ld /var/mobile/LegacyApps/VoiceMicPoC.app /Applications/VoiceMicPoC.app; ls -la /Library/MobileSubstrate/DynamicLibraries/VoiceMicHomeKey.dylib /Library/MobileSubstrate/DynamicLibraries/VoiceMicHomeKey.plist" | sed "s/^/  /"

section "Launch app"
R "/usr/bin/uiopen 'voicemic://' >/dev/null 2>&1" || true
APP_PID=""
for i in $(seq 1 20); do
  sleep 1
  APP_PID=$(R "launchctl list" 2>/dev/null | grep 'UIKitApplication:com.he2000.voicemic' | sed 's/[[:space:]].*//' | tr -d '[:space:]')
  [[ -n "$APP_PID" ]] && break
done
echo "  app PID: $APP_PID"
sleep 4
R "/usr/bin/vm_notify snapshot >/dev/null 2>&1" || true
sleep 2

section "Fetch screenshot + logs"
for i in 1 2 3; do
  if "${SCP[@]}" -o StrictHostKeyChecking=no "root@$IP:/var/mobile/voicemic_screenshot.png" "$REPO/.evidence/step1/device-step1.png" 2>/dev/null; then break; fi
  sleep 2
  R "/usr/bin/vm_notify snapshot >/dev/null 2>&1" || true
done
[[ -f "$REPO/.evidence/step1/device-step1.png" ]] || echo "  WARN: screenshot not fetched"
R "cat /var/mobile/voicemic_tweak.log 2>/dev/null" > "$REPO/.evidence/step1/tweak.log" 2>&1 || true
R "cat /var/mobile/voicemic_app.log 2>/dev/null" > "$REPO/.evidence/step1/app.log" 2>&1 || true

section "Crash delta + safe mode"
AFTER=$(R "ls /var/mobile/Library/Logs/CrashReporter/")
printf "%s\n" "$AFTER" > "$REPO/.evidence/step1/crash-after.txt"
DELTA=$(comm -13 <(printf "%s\n" "$BEFORE" | sort) <(printf "%s\n" "$AFTER" | sort) | grep -E "SpringBoard|VoiceMic" || true)
if [[ -z "$DELTA" ]]; then echo "  zero new SpringBoard/VoiceMic crashes"; else echo "  NEW CRASHES:"; printf "%s\n" "$DELTA" | sed "s/^/    /"; fi
R "ls -la /var/mobile/Library/Logs/CrashReporter/LatestCrash-SpringBoard.plist 2>/dev/null" | sed "s/^/  /"

echo
echo "Deployment finished. App screenshot: $REPO/.evidence/step1/device-step1.png"
