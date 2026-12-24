# Archived prototypes

This directory preserves the older PoC implementation for history only. It is
not built, packaged, deployed, or covered by the v1 release checks.

| Path | Original role |
| --- | --- |
| `desktop-asr/` | Go desktop bridge that listened on port 7801 |
| `ios6-poc-app/` | VoiceMic PoC application |
| `ios6-poc-tweak/` | PoC Home-key tweak, probe, and notification helper |

The current implementation lives in `desktop-ime/`, `ios6-app/`, and
`ios6-tweak/`. The PoC and v1 tweak must not be installed together: they hook
the same SpringBoard methods, share the emergency-off path, and use the same
default port. The v1 tweak package declares a conflict with
`com.he2000.voicemic.tweak` so dpkg refuses that overlapping installation.

Known defects in these prototypes are intentionally not repaired here. If the
PoC has to run again, use the tag/commit it was archived from and verify it in
isolation rather than mixing its packages with v1.
