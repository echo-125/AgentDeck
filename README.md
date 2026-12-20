# AgentDeck Step 1 — iPhone 4s / iOS 6.1.3 VoiceMic PoC

This branch is the clean rewrite. It contains only the step-1 phone PoC:

| Path | Purpose |
| --- | --- |
| `ios6-poc-app/` | `VoiceMicPoC.app` (Objective-C, iOS 6 SDK, armv7, PIE) |
| `ios6-poc-tweak/` | SpringBoard Home-key tweak + read-only method-table probe + `vm_notify` CLI |
| `scripts/` | asset generator, static gates, deploy script |
| `.evidence/step1/` | device probe dump, screenshots, logs, gate output |

## Build (WSL2)

```bash
python scripts/make_assets.py
cd ios6-poc-app && make clean package FINALPACKAGE=1
cd ../ios6-poc-tweak && make clean package FINALPACKAGE=1
cd cli && make clean package FINALPACKAGE=1
cd ../.. && bash scripts/verify-step1.sh
```

## Deploy

```bash
bash scripts/deploy-step1.sh
```

Device: `root@192.168.1.101` (password `alpine`). The script removes the old v0
tweak, installs app + tweak + CLI, clears icon caches, `uicache`, `sbreload`,
polls the new SpringBoard PID, launches the app, snapshots the screen, and diffs
CrashReporter.

## Emergency stop

```bash
ssh root@192.168.1.101 'touch /var/mobile/agentdeck_tweak.off'
ssh root@192.168.1.101 'killall -9 SpringBoard'   # only if the button is already stuck
```

The same switch is on the app screen as `Tweak: 开 / 关`. When OFF exists, both
hooks check it before anything else and the original implementations run.

## Notes

* The Home key is only taken over while `com.he2000.voicemic` is frontmost.
* Short press, double press and power key are never swallowed: the original
  `menuButtonDown:` / `menuButtonUp:` are always called first.
* `quitTopApplication:` is suppressed only during the one up event that ends a
  PTT hold; otherwise it passes through.
* Siri/VoiceControl predicates answer NO only while our app is front and the
  tweak is on; elsewhere they return the stock value.
* The old monolithic implementation is preserved at tag `archive/v0-monolith`.
