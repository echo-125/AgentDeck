#!/usr/bin/env bash
# AgentDeck v1 static gates. Runs in WSL/Linux; verifies the built v1 .debs
# (and the tweak source safety invariants), not build directories.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export THEOS="${THEOS:-$HOME/theos}"
TC="$THEOS/toolchain/linux/iphone/bin"
OTOOL="$TC/otool"; LDID="$TC/ldid"
FAIL=0
pass(){ printf "  \033[1;32mOK\033[0m    %s\n" "$*"; }
fail(){ printf "  \033[1;31mFAIL\033[0m  %s\n" "$*"; FAIL=$((FAIL+1)); }
section(){ echo; printf "\033[1;36m=== %s ===\033[0m\n" "$*"; }

for tool in dpkg-deb file xmllint python3; do
	command -v "$tool" >/dev/null 2>&1 || { echo "verify-step1.sh: missing required tool: $tool" >&2; exit 1; }
done
[[ -x "$OTOOL" ]] || { echo "verify-step1.sh: missing otool at $OTOOL (set THEOS)" >&2; exit 1; }
[[ -x "$LDID" ]] || { echo "verify-step1.sh: missing ldid at $LDID (set THEOS)" >&2; exit 1; }

shopt -s nullglob
app_debs=("$REPO"/packages/com.he2000.agentdeck_*.deb)
tweak_debs=("$REPO"/packages/com.he2000.agentdeck.tweak_*.deb)
shopt -u nullglob
if [[ ${#app_debs[@]} -eq 0 || ${#tweak_debs[@]} -eq 0 ]]; then
	echo "missing v1 debs; build first" >&2
	exit 1
fi
APP_DEB=$(ls -t -- "${app_debs[@]}" | head -n 1)
TWEAK_DEB=$(ls -t -- "${tweak_debs[@]}" | head -n 1)
[[ -n "$APP_DEB" && -n "$TWEAK_DEB" ]] || { echo "missing v1 debs; build first" >&2; exit 1; }

# Extraction area lives inside the workspace (verify.*/ is gitignored) and is
# removed through a quoted variable; the trap no longer expands $WORK unquoted.
WORK=$(mktemp -d "$REPO/verify.XXXXXX") || { echo "verify-step1.sh: mktemp failed" >&2; exit 1; }
cleanup(){ if [[ -n "${WORK:-}" && -d "$WORK" ]]; then rm -rf -- "$WORK"; fi; }
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$WORK/app" "$WORK/tweak"
dpkg-deb -x "$APP_DEB" "$WORK/app" || { echo "failed to extract $APP_DEB" >&2; exit 1; }
dpkg-deb -x "$TWEAK_DEB" "$WORK/tweak" || { echo "failed to extract $TWEAK_DEB" >&2; exit 1; }

APP_DIR="$WORK/app/var/mobile/LegacyApps/AgentDeck.app"
BIN="$APP_DIR/AgentDeck"
TWEAK_DIR="$WORK/tweak/Library/MobileSubstrate/DynamicLibraries"
TWEAK_BIN="$TWEAK_DIR/AgentDeckHomeKey.dylib"
TPLIST="$TWEAK_DIR/AgentDeckHomeKey.plist"
[[ -f "$BIN" ]] || { echo "missing $BIN in $APP_DEB" >&2; exit 1; }
[[ -f "$TWEAK_BIN" ]] || { echo "missing $TWEAK_BIN in $TWEAK_DEB" >&2; exit 1; }

section "Gate 1: armv7 + PIE + EXECUTE"
HV=$("$OTOOL" -hv "$BIN" | tail -1)
if echo "$HV" | grep -q "ARM" && echo "$HV" | grep -q "V7" && echo "$HV" | grep -q "PIE" && echo "$HV" | grep -q "EXECUTE"; then pass "$HV"; else fail "$HV"; fi

section "Gate 2: minimum iOS 6.0 / SDK 6.1"
VMIN=$("$OTOOL" -l "$BIN" | grep -A4 LC_VERSION_MIN_IPHONEOS)
if echo "$VMIN" | grep -q "version 6\.0" && echo "$VMIN" | grep -q "sdk 6\.1"; then pass "min 6.0 / sdk 6.1"; else fail "$(echo "$VMIN" | tr "\n" " ")"; fi

section "Gate 3: forbidden iOS 7+ symbols"
SYM=$("$OTOOL" -oV "$BIN" 2>/dev/null)
for s in NSURLSession UIVisualEffectView NSLayoutConstraint UIAlertController MPRemoteCommandCenter; do
	n=$(printf "%s" "$SYM" | grep -c "$s" || true)
	if [[ "$n" -eq 0 ]]; then pass "$s = 0"; else fail "$s = $n"; fi
done

section "Gate 4: SHA-1 embedded signature"
SIG=$("$LDID" -h "$BIN" 2>&1)
if echo "$SIG" | grep -q "Hash choices=sha1" && echo "$SIG" | grep -q "location=embedded"; then pass "sha1 embedded"; else fail "$(echo "$SIG" | grep -i hash | tr "\n" " ")"; fi

section "Gate 5: gzip debs"
for d in "$APP_DEB" "$TWEAK_DEB"; do
	DESC=$(file -b "$d")
	if [[ "$DESC" == *"compression gz"* || "$DESC" == *"gzip"* ]]; then pass "$(basename "$d") gzip"; else fail "$(basename "$d") not gzip: $DESC"; fi
done

section "Gate 5b: maintainer scripts are LF-only + executable"
for d in "$APP_DEB" "$TWEAK_DEB"; do
	base=$(basename "$d")
	ctrl="$WORK/ctrl-$base"
	if ! dpkg-deb -e "$d" "$ctrl"; then fail "$base control archive"; continue; fi
	for s in preinst postinst prerm postrm; do
		[[ -f "$ctrl/$s" ]] || continue
		if grep -q $'\r' "$ctrl/$s"; then fail "$base DEBIAN/$s contains CR"; else pass "$base DEBIAN/$s is LF-only"; fi
		if [[ -x "$ctrl/$s" ]]; then pass "$base DEBIAN/$s executable"; else fail "$base DEBIAN/$s not executable"; fi
	done
done

section "Gate 6: Info.plist status bar + icon + URL scheme rules"
PLIST="$APP_DIR/Info.plist"
xmllint --noout "$PLIST" || fail "Info.plist XML"
if python3 - "$PLIST" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
assert p.get("UIStatusBarHidden") is False
assert "UIPrerenderedIcon" not in p
assert "CFBundleIcons" not in p
assert p.get("CFBundleIdentifier") == "com.he2000.agentdeck"
assert p.get("CFBundleExecutable") == "AgentDeck"
schemes = [s for t in p.get("CFBundleURLTypes", []) for s in t.get("CFBundleURLSchemes", [])]
assert "agentdeck" in schemes, schemes
print("plist ok")
PY
then pass "UIStatusBarHidden=NO, no UIPrerenderedIcon/CFBundleIcons, bundle id + agentdeck:// scheme"; else fail "plist assertions"; fi

section "Gate 7: icon sizes + RGBA bitmaps with baked rounded corners"
python3 - "$APP_DIR" <<'PY'
import os, struct, sys
app = sys.argv[1]
want = {"Icon.png": (57, 57), "Icon@2x.png": (114, 114), "Icon-Small.png": (29, 29), "Icon-Small@2x.png": (58, 58)}
ok = True
for n, (w, h) in want.items():
    p = os.path.join(app, n)
    if not os.path.isfile(p):
        print("MISSING", n); ok = False; continue
    d = open(p, "rb").read(33)
    W, H = struct.unpack(">II", d[16:24])
    # v1 icons are generated by ios6-app/scripts/make_icon.py as 8-bit RGBA
    # (color type 6) with the rounded corners and gloss baked into the bitmap.
    if (W, H) != (w, h) or d[24] != 8 or d[25] != 6:
        print("BAD", n, W, H, "depth", d[24], "colortype", d[25]); ok = False
print("ICONS", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
if [[ $? -eq 0 ]]; then pass "4 RGBA icons exact size"; else fail "icon gate"; fi

section "Gate 8: every fixed bitmap has exact @1x/@2x pair"
python3 - "$APP_DIR" <<'PY'
import os, struct, sys
app = sys.argv[1]; ok = True
for n in sorted(os.listdir(app)):
    if not n.endswith(".png") or "@2x" in n or n.startswith("Icon") or n == "bg_app.png":
        continue
    p1 = os.path.join(app, n); p2 = os.path.join(app, n.replace(".png", "@2x.png"))
    if not os.path.isfile(p2):
        print("MISSING", p2); ok = False; continue
    def sz(p):
        d = open(p, "rb").read(24); return struct.unpack(">II", d[16:24])
    a, b = sz(p1), sz(p2)
    if b != (a[0] * 2, a[1] * 2):
        print("MISMATCH", n, a, b); ok = False
print("PAIRS", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
if [[ $? -eq 0 ]]; then pass "all @2x are exactly 2x"; else fail "bitmap pair gate"; fi

section "Gate 9: tweak armv7 + SHA-1 embedded signature"
THV=$("$OTOOL" -hv "$TWEAK_BIN" | tail -1)
if echo "$THV" | grep -q "ARM" && echo "$THV" | grep -q "V7"; then pass "$THV"; else fail "$THV"; fi
TSIG=$("$LDID" -h "$TWEAK_BIN" 2>&1)
if echo "$TSIG" | grep -q "Hash choices=sha1" && echo "$TSIG" | grep -q "location=embedded"; then pass "tweak sha1 embedded"; else fail "$(echo "$TSIG" | grep -i hash | tr "\n" " ")"; fi

section "Gate 10: tweak filter + safety invariants"
if [[ -f "$TPLIST" ]] && grep -q "com.apple.springboard" "$TPLIST" && ! grep -q "com.he2000.agentdeck" "$TPLIST"; then pass "filter = SpringBoard only"; else fail "filter"; fi
TW="$REPO/ios6-tweak/Tweak.xm"
if [[ -f "$TW" ]]; then
	# Strip // comments before the "must not appear" checks: the header comment
	# names the forbidden XPC helper to explain why it is not used.
	TW_CODE=$(sed 's|//.*||' "$TW")
	if grep -qF "menuButtonDown:" "$TW" && grep -qF "menuButtonUp:" "$TW" && grep -qF "origMenuDown" "$TW" && grep -qF "origMenuUp" "$TW"; then
		pass "down/up handlers present with original-call passthrough symbols"
	else
		fail "down/up handler passthrough missing"
	fi
	if grep -qF "/var/mobile/agentdeck_tweak.off" "$TW"; then pass "OFF kill-switch path present"; else fail "OFF kill-switch path missing"; fi
	if printf '%s\n' "$TW_CODE" | grep -qE "handleHomeButtonSinglePressUp|handleHomeButtonSinglePressDown"; then
		fail "guessed/nonexistent home selector hooked"
	else
		pass "no guessed home selector hooked"
	fi
	if printf '%s\n' "$TW_CODE" | grep -qF "SBSCopyFrontmostApplicationDisplayIdentifier"; then
		fail "XPC frontmost lookup present (deadlocks SpringBoard on iOS 6)"
	else
		pass "no XPC/Mach frontmost lookup"
	fi
	if grep -qF "_accessibilityFrontMostApplication" "$TW"; then pass "in-process frontmost lookup present"; else fail "in-process frontmost lookup missing"; fi
	if grep -qF "shouldEnterAssistant" "$TW" && grep -qF "shouldEnterVoiceControl" "$TW"; then
		pass "Siri/VoiceControl predicates hooked"
	else
		fail "Siri/VoiceControl predicate hooks missing"
	fi
else
	fail "missing $TW"
fi

section "Gate 11: binaries carry no archived PoC identifiers"
APP_SYM=$("$OTOOL" -oV "$BIN" 2>/dev/null)
LEGACY=$(printf "%s" "$APP_SYM" | grep -icE "com\.he2000\.voicemic|VoiceMicPoC|VoiceMicHomeKey|pc-hub" || true)
if [[ "$LEGACY" -eq 0 ]]; then pass "no legacy PoC identifiers in app binary"; else fail "unexpected legacy symbols in app ($LEGACY)"; fi
TWEAK_SYM=$("$OTOOL" -oV "$TWEAK_BIN" 2>/dev/null)
TLEGACY=$(printf "%s" "$TWEAK_SYM" | grep -icE "com\.he2000\.voicemic|VoiceMic|pc-hub" || true)
if [[ "$TLEGACY" -eq 0 ]]; then pass "no legacy PoC identifiers in tweak dylib"; else fail "unexpected legacy symbols in tweak ($TLEGACY)"; fi

echo
if [[ $FAIL -eq 0 ]]; then echo "ALL STATIC GATES PASSED"; exit 0; else echo "$FAIL STATIC GATE(S) FAILED"; exit 1; fi
