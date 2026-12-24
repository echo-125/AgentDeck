#!/usr/bin/env bash
# Theos packaging hook for ios6-tweak. The implementation is shared with
# ios6-app and lives in <repo>/scripts/deb-pack.sh.
#
# Theos runs this as ./scripts/deb_pack.sh from ios6-tweak/, so resolve the
# shared file from this script's own directory instead of the caller's cwd.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMMON="$SCRIPT_DIR/../../scripts/deb-pack.sh"
[[ -f "$COMMON" ]] || { echo "deb_pack.sh: missing shared implementation: $COMMON" >&2; exit 1; }

# shellcheck source=../../scripts/deb-pack.sh
source "$COMMON"
deb_pack_main "$COMMON" "$@"
