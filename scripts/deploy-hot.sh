#!/usr/bin/env bash
# Hot-replace the AgentDeck binaries on the device.
#
# This is the iteration loop: it copies the freshly built .app and .dylib over
# the installed ones and reloads SpringBoard, WITHOUT building or installing a
# .deb. Packaging happens once, at the very end, after the device has been
# verified by hand.
#
# Usage:  bash scripts/deploy-hot.sh [app|tweak|all]
set -euo pipefail

DEVICE=${DEVICE:-192.168.1.101}
PASSWORD=${PASSWORD:-alpine}
WHAT=${1:-all}

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The binary lives in the per-arch directory; Info.plist and resources are staged
# one level up in the shared bundle directory.
APP_BIN="$REPO/ios6-app/.theos/obj/debug/armv7/AgentDeck.app/AgentDeck"
APP_PLIST="$REPO/ios6-app/.theos/obj/debug/AgentDeck.app/Info.plist"
TWEAK_BIN="$REPO/ios6-tweak/.theos/obj/debug/armv7/AgentDeckHomeKey.dylib"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa
          -o LogLevel=ERROR)
remote() { sshpass -p "$PASSWORD" ssh "${SSH_OPTS[@]}" "root@$DEVICE" "$@"; }
copy()   { sshpass -p "$PASSWORD" scp "${SSH_OPTS[@]}" "$@"; }

if [[ "$WHAT" == "app" || "$WHAT" == "all" ]]; then
    [[ -f "$APP_BIN" ]] || { echo "missing $APP_BIN (build first)" >&2; exit 1; }
    [[ -f "$APP_PLIST" ]] || { echo "missing $APP_PLIST (build first)" >&2; exit 1; }
    echo "==> hot-replacing app"
    # Kill the running instance first: overwriting a mapped Mach-O on iOS 6
    # leaves the old image running.
    remote 'killall -9 AgentDeck 2>/dev/null || true'
    remote 'mkdir -p /var/mobile/LegacyApps/AgentDeck.app'
    copy "$APP_BIN" "root@$DEVICE:/var/mobile/LegacyApps/AgentDeck.app/AgentDeck"
    copy "$APP_PLIST" "root@$DEVICE:/var/mobile/LegacyApps/AgentDeck.app/Info.plist"
    remote 'chmod 0755 /var/mobile/LegacyApps/AgentDeck.app/AgentDeck;
            chmod 0644 /var/mobile/LegacyApps/AgentDeck.app/Info.plist;
            chown -R mobile:mobile /var/mobile/LegacyApps/AgentDeck.app'
    # Icon + symlink, per the LegacyApps rule.
    remote 'if [ -e /Applications/AgentDeck.app ] && [ ! -L /Applications/AgentDeck.app ]; then
                rm -rf /Applications/AgentDeck.app; fi
            ln -sfn /var/mobile/LegacyApps/AgentDeck.app /Applications/AgentDeck.app'
fi

if [[ "$WHAT" == "tweak" || "$WHAT" == "all" ]]; then
    [[ -f "$TWEAK_BIN" ]] || { echo "missing $TWEAK_BIN (build first)" >&2; exit 1; }
    echo "==> hot-replacing tweak"
    copy "$TWEAK_BIN" "root@$DEVICE:/Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib"
    # The filter plist is what tells MobileSubstrate to inject into SpringBoard.
    # Without it the dylib is copied but never loaded.
    copy "$REPO/ios6-tweak/AgentDeckHomeKey.plist" \
         "root@$DEVICE:/Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist"
    remote 'chmod 0755 /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.dylib;
            chmod 0644 /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.plist;
            chown root:wheel /Library/MobileSubstrate/DynamicLibraries/AgentDeckHomeKey.*'
fi

echo "==> reloading SpringBoard"
remote 'rm -f /var/mobile/Library/Caches/com.apple.SpringBoard/*.csstore 2>/dev/null || true
        /usr/bin/uicache >/dev/null 2>&1 || true
        killall -9 SpringBoard 2>/dev/null || true'
sleep 8
echo "==> waiting for SpringBoard"
for i in $(seq 1 20); do
    # `ps` and `pgrep` are not installed on this device; `killall -0` is the
    # portable way to ask whether the process exists.
    if remote 'killall -0 SpringBoard 2>/dev/null'; then
        echo "SpringBoard is running"
        break
    fi
    sleep 1
done

echo "==> verifying the tweak actually loaded"
remote 'cat /var/mobile/agentdeck_tweak.log 2>/dev/null'

echo "==> launching app"
remote 'su mobile -c "open com.he2000.agentdeck" 2>/dev/null || \
        /usr/bin/open com.he2000.agentdeck 2>/dev/null || true'
sleep 3
echo "done"
