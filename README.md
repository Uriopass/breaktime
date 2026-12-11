# BreakTime

A tiny macOS menu-bar app that forces you to take a break every hour — by dropping a
**gravitationally-lensing black hole** on your screen.

![BreakTime lensing its own GitHub page](screenshot.png)

- Tracks real keyboard/mouse activity (hardware events only — `caffeinate` and synthetic
  input don't count). After **1 hour** of use without a **3-minute** pause, a black hole appears.
- The black hole drifts around the screen and **warps the desktop behind it** with a real-time
  Metal shader (Schwarzschild thin-lens deflection, photon ring, a slow frame-drag twist).
- It **grows while you keep working** and shrinks when you stop. A countdown sits in the middle.
- The break lasts **3 minutes** regardless of what you do — or click the horizon **5 times** to destroy it.
- Drag the horizon to move the black hole out of the way; it keeps drifting from wherever you drop it.
- Everything outside the horizon clicks through to your apps as normal; it never steals keyboard focus.
- Multiple displays get one black hole each, sharing the timer and the click count.
- Idle for 3 minutes at any time and the work timer resets. Work time survives relaunches and reboots;
  killing the app mid-break just resumes the remaining break on relaunch.
- Once a day, while you are away, it quietly relaunches itself: macOS leaks window-server state into
  long-running menu-bar apps, and a copy left up for weeks ends up burning CPU on every mouse move.

## Install

Requires macOS 13+ and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/Uriopass/breaktime && cd breaktime
./build.sh          # builds BreakTime.app and installs it to /Applications
open /Applications/BreakTime.app
```

The app lives in the menu bar (no Dock icon) and registers itself as a login item.
On first run macOS asks for **Screen Recording** — that's what the lens uses to see the desktop
behind it. Grant it, then quit and relaunch. If you'd rather not, set **Distortion → Off** in the
menu: the black hole still works, it just doesn't warp anything and needs no permission.

### Keeping the permission across rebuilds

macOS ties the Screen Recording grant to the app's code signature, and ad-hoc signatures change
on every build. If you plan to hack on it, create a local signing certificate once:

```bash
./make-signing-cert.sh
```

`build.sh` picks it up automatically from then on, and the grant sticks.

## Menu

| Item | |
|---|---|
| Dismiss black hole | End the current break |
| Force break now | Start a break immediately |
| Reset timer | Zero the work counter |
| Disable for | Pause BreakTime for 1 / 3 / 6 / 12 / 24 hours; the menu bar shows `off 3h` and **Enable now** cancels early |
| Distortion | Off / Subtle / Medium / Strong — applies live |
| Start at login | Toggle the login item |
| Show ping in menu bar | Off by default. Pings 8.8.8.8 every 5 s and shows the latency next to the timer, with a green / yellow / red dot (< 50 ms / < 150 ms / worse or down) |

## Settings

**Settings…** (⌘,) in the menu opens a window where every option has a slider and a numeric
field for precise values. Changes apply immediately, even to a black hole already on screen,
and are saved. Sections:

- **Schedule** — work before a break, break length, idle-reset threshold, the window in which
  input counts as working, clicks to destroy.
- **Size** — start / min / max radius, grow rate while working, shrink rate while resting, easing.
- **Lens** — distortion strength (0 turns capture off), lens size, twist, photon ring, glow, horizon opacity.
- **Motion** — speed and how much of the screen it roams.

`open BreakTime.app --args --test` runs with short durations (10 s work, 25 s break), triggers a
break at launch, and doesn't save settings changes.

## How it works

- **Idle detection** — `CGEventSource.secondsSinceLastEventType` with `.hidSystemState` for keys, clicks and
  scrolls, plus cursor displacement for the mouse (keep-awake tools like Caffeine post fake `mouseMoved`
  events that never move the cursor); no accessibility permission needed. The timer polls every 30 s and
  compares wall-clock timestamps of consecutive inputs, so rest spent with the lid closed still counts.
- **Capture** — ScreenCaptureKit streams the display (this app's own windows excluded) straight into a Metal texture.
- **Rendering** — a full-screen transparent overlay window at screen-saver level with an `MTKView`; one fragment
  shader does the lensing. Only pixels inside the lens are drawn, so the rest of the window is invisible.
- **Clicks** — the window toggles `ignoresMouseEvents` every frame depending on whether the cursor is over the horizon.
- **Motion** — position is a weighted sum of incommensurate sinusoids per axis: C∞ smooth and bounded by
  construction, so no edge bounces or clamps ever kink the path. Size changes go through a critically-damped spring.

Single Swift file, no dependencies, compiled with `swiftc`.
