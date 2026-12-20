#!/usr/bin/env bash
# VoiceMic Step-1 static gates. Runs in WSL; verifies the .debs, not build dirs.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export THEOS="${THEOS:-$HOME/theos}"
TC="$THEOS/toolchain/linux/iphone/bin"
OTOOL="$TC/otool"; LDID="$TC/ldid"
FAIL=0
pass(){ printf "  \033[1;32mOK\033[0m    %s\n" "$*"; }
fail(){ printf "  \033[1;31mFAIL\033[0m  %s\n" "$*"; FAIL=$((FAIL+1)); }
section(){ echo; printf "\033[1;36m=== %s ===\033[0m\n" "$*"; }

APP_DEB=$(ls -t "$REPO"/packages/com.he2000.voicemic_*.deb 2>/dev/null | head -1)
TWEAK_DEB=$(ls -t "$REPO"/packages/com.he2000.voicemic.tweak_*.deb 2>/dev/null | head -1)
[[ -n "$APP_DEB" && -n "$TWEAK_DEB" ]] || { echo "missing debs; build first" >&2; exit 1; }
WORK=$(mktemp -d "$REPO/.verify.XXXXXX"); trap "rm -rf $WORK" EXIT
mkdir -p "$WORK/app" "$WORK/tweak"
dpkg-deb -x "$APP_DEB" "$WORK/app"
dpkg-deb -x "$TWEAK_DEB" "$WORK/tweak"
APP_DIR=$(find "$WORK/app/var/mobile/LegacyApps" -maxdepth 1 -name "*.app" | head -1)
BIN="$APP_DIR/VoiceMicPoC"

section "Gate 1: armv7 + PIE + EXECUTE"
HV=$("$OTOOL" -hv "$BIN" | tail -1)
if echo "$HV" | grep -q "ARM" && echo "$HV" | grep -q "V7" && echo "$HV" | grep -q "PIE" && echo "$HV" | grep -q "EXECUTE"; then pass "$HV"; else fail "$HV"; fi

section "Gate 2: minimum iOS 6.0 / SDK 6.1"
VMIN=$("$OTOOL" -l "$BIN" | grep -A4 LC_VERSION_MIN_IPHONEOS)
if echo "$VMIN" | grep -q "version 6\.0" && echo "$VMIN" | grep -q "sdk 6\.1"; then pass "min 6.0 / sdk 6.1"; else fail "$(echo "$VMIN" | tr "\n" " ")"; fi

section "Gate 3: forbidden iOS 7+ symbols"
SYM=$("$OTOOL" -oV "$BIN" 2>/dev/null)
BAD=0
for s in NSURLSession UIVisualEffectView NSLayoutConstraint UIAlertController MPRemoteCommandCenter; do
  n=$(printf "%s" "$SYM" | grep -c "$s" || true)
  if [[ "$n" -eq 0 ]]; then pass "$s = 0"; else fail "$s = $n"; BAD=1; fi
done

section "Gate 4: SHA-1 embedded signature"
SIG=$("$LDID" -h "$BIN" 2>&1)
if echo "$SIG" | grep -q "Hash choices=sha1" && echo "$SIG" | grep -q "location=embedded"; then pass "sha1 embedded"; else fail "$(echo "$SIG" | grep -i hash | tr "\n" " ")"; fi

section "Gate 5: gzip debs"
for d in "$APP_DEB" "$TWEAK_DEB"; do
  DESC=$(file -b "$d")
  if [[ "$DESC" == *"compression gz"* || "$DESC" == *"gzip"* ]]; then pass "$(basename "$d") gzip"; else fail "$(basename "$d") not gzip: $DESC"; fi
done

section "Gate 6: Info.plist status bar + icon rules"
PLIST="$APP_DIR/Info.plist"
xmllint --noout "$PLIST" || fail "Info.plist XML"
if /usr/bin/python3 - "$PLIST" <<PY
import plistlib,sys
p=plistlib.load(open(sys.argv[1],"rb"))
assert p.get("UIStatusBarHidden") is False
assert "UIPrerenderedIcon" not in p
assert "CFBundleIcons" not in p
assert p.get("CFBundleIdentifier")=="com.he2000.voicemic"
print("plist ok")
PY
then pass "UIStatusBarHidden=NO, no UIPrerenderedIcon/CFBundleIcons"; else fail "plist assertions"; fi

section "Gate 7: icon sizes, no alpha, @2x pairing"
python3 - "$APP_DIR" <<PY
import os,struct,sys
app=sys.argv[1]
want={"Icon.png":(57,57),"Icon@2x.png":(114,114),"Icon-Small.png":(29,29),"Icon-Small@2x.png":(58,58)}
ok=True
for n,(w,h) in want.items():
    p=os.path.join(app,n)
    if not os.path.isfile(p): print("MISSING",n); ok=False; continue
    d=open(p,"rb").read(33)
    W,H=struct.unpack(">II",d[16:24])
    if (W,H)!=(w,h) or d[25]!=2: print("BAD",n,W,H,d[25]); ok=False
print("ICONS", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
[[ $? -eq 0 ]] && pass "4 opaque icons exact size" || fail "icon gate"

section "Gate 8: every fixed bitmap has exact @1x/@2x pair"
python3 - "$APP_DIR" <<PY
import os,struct,sys
app=sys.argv[1]; ok=True
for n in sorted(os.listdir(app)):
    if not n.endswith(".png") or "@2x" in n or n.startswith("Icon") or n=="bg_app.png": continue
    p1=os.path.join(app,n); p2=os.path.join(app,n.replace(".png","@2x.png"))
    if not os.path.isfile(p2): print("MISSING",p2); ok=False; continue
    def sz(p):
        d=open(p,"rb").read(24); return struct.unpack(">II",d[16:24])
    a,b=sz(p1),sz(p2)
    if b!=(a[0]*2,a[1]*2): print("MISMATCH",n,a,b); ok=False
print("PAIRS","PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
[[ $? -eq 0 ]] && pass "all @2x are exactly 2x" || fail "bitmap pair gate"

section "Gate 9: no runtime rounded corners / masksToBounds"
if grep -R "cornerRadius\|masksToBounds" "$REPO/ios6-poc-app/src" >/dev/null; then fail "runtime corner rounding found"; else pass "bitmaps only"; fi

section "Gate 10: tweak filter + safety audit"
TPLIST="$WORK/tweak/Library/MobileSubstrate/DynamicLibraries/VoiceMicHomeKey.plist"
if grep -q "com.apple.springboard" "$TPLIST" && ! grep -q "com.he2000.voicemic" "$TPLIST"; then pass "filter = SpringBoard only"; else fail "filter"; fi
TW="$REPO/ios6-poc-tweak/Tweak.xm"
LINES=$(grep -c "" "$TW")
[[ "$LINES" -lt 180 ]] && pass "Tweak.xm = $LINES lines (<180)" || fail "Tweak.xm = $LINES lines"
if grep -q "if (origMenuDown) origMenuDown(self, _cmd, event);" "$TW" && grep -q "if (origMenuUp) origMenuUp(self, _cmd, event);" "$TW"; then pass "down/up passthrough present"; else fail "missing passthrough"; fi
if grep -q "if (ADOff()) { ADReset(\"off\"); return; }" "$TW"; then pass "OFF checked in both handlers"; else fail "OFF check missing"; fi
if grep -q "handleHomeButtonSinglePressUp\|handleHomeButtonSinglePressDown" "$TW"; then
  fail "guessed/nonexistent home selector hooked"
else
  pass "no guessed home selector hooked"
fi
if grep -q "ADQuitTop" "$TW"; then
  if grep -q "if (gPTT && ADShouldEngage())" "$TW" && grep -q "origQuitTop(self, _cmd, event)" "$TW"; then
    pass "quitTopApplication suppression is PTT-gated with passthrough"
  else
    fail "quitTopApplication suppression is not safely gated"
  fi
else
  pass "return-to-home action not hooked (safe fallback)"
fi

section "Gate 11: App binary has no tweak-only notification/network leftovers"
LEGACY=$(grep -icE "CFSocket|pc-hub|com\.he2000\.agentdeck" <<<"$("$OTOOL" -oV "$BIN")" || true)
if [[ "$LEGACY" -eq 0 ]]; then pass "no legacy hub symbols"; else fail "unexpected legacy symbols ($LEGACY)"; fi

echo
if [[ $FAIL -eq 0 ]]; then echo "ALL STATIC GATES PASSED"; exit 0; else echo "$FAIL STATIC GATE(S) FAILED"; exit 1; fi
