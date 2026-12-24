# Step 1 — iOS 6.1.3 SpringBoard method dump & hook decision

Probe: `ios6-poc-tweak/probe/Probe.m` (read-only; no hooks, no private calls).
Installed as `com.he2000.agentdeck.step1probe`, run on the real iPhone 4s at
`192.168.1.101`, dump captured to `.evidence/step1/probe-ios6.1.3.log`
(1003 lines, 7563 runtime classes scanned).

## 1. Real methods found (excerpt of keyword-filtered dump)

### SpringBoard (UIApplication subclass, 259 instance methods)

```
- (void)menuButtonDown:(GSEventRef)event;        // v12@0:4^{__GSEvent=}8
- (void)menuButtonUp:(GSEventRef)event;          // v12@0:4^{__GSEvent=}8
- (void)quitTopApplication:(GSEventRef)event;    // v12@0:4^{__GSEvent=}8
- (void)lockButtonDown:(GSEventRef)event;
- (void)lockButtonUp:(GSEventRef)event;
- (double)_menuHoldTime;
- (void)_menuButtonWasHeld;
- (void)_handleMenuButtonEvent;
- (void)handleMenuDoubleTap;
- (void)clearMenuButtonTimer;
- (void)cancelMenuButtonRequests;
- (void)setMenuButtonInterceptApp:(id)app forever:(BOOL)forever;
- (id)menuButtonInterceptApp;
- (BOOL)menuButtonInterceptAppEnabledForever;
- (BOOL)isLocked;
```

### SBUIController (217 instance methods)

```
- (BOOL)handleMenuDoubleTap;
- (BOOL)clickedMenuButton;
- (int)_dismissSheetsAndDetermineAlertStateForMenuClickOrSystemGesture;
- (void)dismissAssistantAnimated:(BOOL)animated;
```

### SBAssistantController (47 instance / 7 class methods)

There is **no** `handleSiriButtonDownEventFromSource:activationEvent:`,
`handleSiriButtonUpEventFromSource:`, `handleHomeButtonSinglePressUp`,
`handleHomeButtonSinglePressDown` or `handleHomeButtonDoublePress` on this
firmware. Those selectors were guesses in v0 and never existed.

Relevant real members:

```
+ (BOOL)shouldEnterAssistant;
+ (BOOL)supportedAndEnabled;
+ (BOOL)isAssistantVisible;
- (void)dismissAssistant;
- (void)dismissAssistantForAlertActivation:(id)alert;
- (BOOL)pluginWantsActivationEvent:(int)event interval:(double *)interval;
```

### Runtime scan for Assistant / VoiceControl classes

```
SBVoiceControlController
  - (BOOL)handleHomeButtonHeld;                  // <- the Siri/VoiceControl hold entry
  - (void)preheatForMenuButtonWithFireDate:(id)date;
  - (void)configureVoiceControl;
SBVoiceControlAlert
  + (BOOL)shouldEnterVoiceControl;
  + (void)resetVoiceControlIfNecessary:(BOOL)flag;
  - (id)initFromMenuButton;
  - (BOOL)handleMenuButtonTap;
SBVoiceControlAlertDisplay
  - (BOOL)_wasTriggeredByMenu;
  - (void)handleButtonUpCancel;
ACAssistantController   (Siri UI plugin)
  - (BOOL)handledMenuButtonDownEvent;
  - (BOOL)handledMenuButtonTap;
  - (void)_beginListeningForAssistantActivationGesture;
```

## 2. Chosen hook set (final `Tweak.xm`, 167 lines)

| Hook | Kind | Behaviour |
| --- | --- | --- |
| `-[SpringBoard menuButtonDown:]` | key event | original called **first**, then PTT arm + 280 ms hold timer + 15 s watchdog |
| `-[SpringBoard menuButtonUp:]` | key event | original called **first**, then PTT stop + duration log |
| `+[SBAssistantController shouldEnterAssistant]` | predicate | returns NO only while `(gArmed \|\| gPTT) && app front && tweak on`; otherwise stock |
| `+[SBVoiceControlAlert shouldEnterVoiceControl]` | predicate | same gating |

**Not hooked:** `quitTopApplication:` (the return-to-home action). v0 hooked a
non-existent single-press method and, in later attempts, considered intercepting
the home action; that is the exact class of change that twice bricked the key.
This step deliberately keeps it untouched.

## 3. Consequences (explicit trade-offs)

* **Siri during a long press:** the two predicates are the only suppression. They
  are gated to an armed hold in our app, so a normal long press in our app should
  not open Siri. They return the stock value everywhere else (home screen, lock
  screen, other apps), so Siri/Voice Control are unchanged there.
* **Release after a long press:** because `quitTopApplication:` is not hooked,
  SpringBoard may still perform its normal single-press action on release. This
  is the accepted safety trade-off: the key can never get stuck, but the app may
  drop to the home screen after a PTT release. The app has a permanent `退出`
  button and the `Tweak: 开/关` switch for recovery.
* **Short press / double press / power key:** down/up always reach the original
  first and are never swallowed, so the stock state machine is intact. The
  predicates do not run during a short press (armed is cleared on up).

## 4. OFF switch

`/var/mobile/agentdeck_tweak.off` is checked as the first statement of both key
hooks and both predicates. If present, every path is pure passthrough. The app
writes/removes the same file from the `Tweak: 开/关` button.
