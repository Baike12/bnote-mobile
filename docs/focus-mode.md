# Focus mode

Two layers, one switch:

| Layer | Needs | What it does |
|---|---|---|
| In-app session | nothing | full-screen countdown, no pause, exit only with a 20-character reason, plan reminders, stats, Live Activity |
| Screen Time shield | paid Apple Developer Program + Family Controls | the system shields other apps and websites during a session and during planned blocks |

The in-app layer always builds and installs, including with the free 7-day
personal team. The Screen Time layer is opt-in at project-generation time.

## Build

```bash
# In-app only (free team works)
scripts/install-device.sh

# With the three Screen Time extensions (paid ADP team required)
FOCUS_SCREEN_TIME=1 scripts/install-device.sh
```

`FOCUS_SCREEN_TIME=1` regenerates the project from
`ios/project-screen-time.yml`, which includes `project.yml` and adds:

- `FocusDeviceActivityMonitor` — applies/clears the plan shield at block boundaries
- `FocusShieldConfiguration` — the overlay copy and countdown
- `FocusShieldAction` — the shield button (only `.close` is possible on iOS 18)

The app, the three extensions and the App Group need the
`com.apple.developer.family-controls` entitlement and
`group.com.baike.bnotemobile`. Development builds work with a paid team
without Apple review; TestFlight/App Store builds additionally need the
Family Controls (Distribution) request:

<https://developer.apple.com/contact/request/family-controls-distribution>

Free personal teams cannot use Family Controls at all (Apple's supported
capabilities table lists it under ADP only, `Development only`).

## What is in the app

- `Core/Focus/FocusCore.swift` — pure session, plan, exit-reason and stats model
- `Core/Focus/FocusStore.swift` — the single writer of the session state
- `Core/Focus/FocusStorage.swift` — `Application Support/bnote/focus-state.json`
- `Core/Focus/FocusNotifications.swift` — end-of-session and block-start notifications
- `Core/Focus/FocusLiveActivityController.swift` + `Shared/FocusActivityAttributes.swift`
- `Core/Focus/ScreenTime/FocusShared.swift` — shield stores, App Group bridge
- `Core/Focus/ScreenTime/FocusScreenTime.swift` — authorization, selection, monitors
- `Features/Focus/` — tab, immersive session, exit sheet, plan grid, shield settings

The two shield stores (`bnote.focus.session` and `bnote.focus.schedule`) are
separate, so ending a manual session cannot clear a planned hour and vice
versa. The app applies the session shield; the monitor extension owns the
schedule shield; both clear at their own end.

## Planned blocks

The plan is the desktop app's shape: every hour focuses unless marked as rest,
50 minutes of focus then a 10 minute break, today and tomorrow. Without Screen
Time it only sends local reminders. With Screen Time the app converts the next
20 focus windows into one-shot `DeviceActivity` schedules; the monitor applies
the shield even while bnote is closed. The two-day horizon is refreshed every
time bnote comes to the foreground.

`DeviceActivity` cannot express a daily-repeating schedule with per-date rest
exceptions, so the monitors are one-shot and the horizon is deliberately
short.

## Limits (Apple platform, not this app)

- Users can revoke Screen Time access or delete bnote; the shield disappears.
- Settings, Phone and some system apps are not shieldable.
- Notifications are not silenced; the system Focus mode has no third-party API.
- A shield cannot open bnote on iOS 18 (no API); its button returns home.
- The app cannot block app switching without the Screen Time entitlement.

## Verification

```bash
swiftc ios/BnoteMobile/Core/Focus/FocusCore.swift scripts/focus-check/main.swift -o /tmp/focus-check
/tmp/focus-check
```

Unit tests: `ios/BnoteMobileTests/FocusTests.swift` (app-hosted XCTest).
Screen Time behavior can only be verified on a real device signed into a paid
team; the simulator does not grant Family Controls authorization.
