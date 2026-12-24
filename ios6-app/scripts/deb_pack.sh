#!/usr/bin/env bash
# Theos packaging hook for ios6-app. The implementation is shared with
# ios6-tweak and lives in <repo>/scripts/deb-pack.sh.
#
# Theos runs this as ./scripts/deb_pack.sh from ios6-app/, so resolve the
# shared file from this script's own directory instead of the caller's cwd.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="$SCRIPT_DIR/../../scripts/deb-pack.sh"
[[ -f "$COMMON" ]] || { echo "deb_pack.sh: missing shared implementation: $COMMON" >&2; exit 1; }

# shellcheck source=../../scripts/deb-pack.sh
source "$COMMON"
deb_pack_main "$COMMON" "$@"
