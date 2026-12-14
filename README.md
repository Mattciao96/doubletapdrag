<p align="center"><img src="site/icon-512.png" width="128" alt="DoubleTapDrag icon"></p>

# DoubleTapDrag

**Zero-delay double tap and drag for your Mac trackpad, like on Windows.** Lift your finger and the item drops right there: no drag lock, no waiting, no extra tap to let go.

**[Download DoubleTapDrag](https://github.com/Mattciao96/doubletapdrag/releases/latest/download/DoubleTapDrag.dmg)** | [Website](https://doubletapdrag.pages.dev)

## Why

macOS has three ways to drag with the trackpad, and none of them works like Windows, where the drag ends the moment your finger leaves the touchpad.

| Option | When you lift your finger |
| --- | --- |
| macOS: Without Drag Lock | Keeps holding for about half a second, in case you touch again |
| macOS: With Drag Lock | Keeps holding until you tap again |
| macOS: Three-Finger Drag | A different gesture: you drag with three fingers |
| **DoubleTapDrag** | **Drops instantly** |

There is no setting or hidden preference that removes the wait.

## Install

1. Download `DoubleTapDrag.dmg`, open it and drag **DoubleTapDrag** into **Applications**.
2. Open it. DoubleTapDrag isn't notarized by Apple, so macOS blocks the first launch: go to **System Settings › Privacy & Security** and click **Open Anyway**.
3. The setup window checks everything DoubleTapDrag needs and has a button for each step:
   - **Accessibility** allowed, in Privacy & Security
   - **Tap to click** on, in Trackpad settings
   - **Use trackpad for dragging** off, in Accessibility › Pointer Control › Trackpad Options, so macOS's own dragging doesn't compete
   - no other tap-and-drag app running at the same time

It ticks each one as you go. Open it again any time from the menu bar icon › **Setup…**. The menu bar icon also lets you pause DoubleTapDrag, change the settings below, open it at login or quit it.

Prefer a zip? `DoubleTapDrag.zip` on the [releases page](https://github.com/Mattciao96/doubletapdrag/releases/latest) has the same app.

**Updating:** from 1.1.1 on, every release is signed with the same certificate, so macOS keeps DoubleTapDrag's Accessibility permission when you update. Coming from 1.1.0 or earlier, allow it once more: in **Accessibility**, select DoubleTapDrag, remove it with **−**, then add the new copy with **+**.

## Use

- **Double tap and drag:** tap, then put your finger down again and move. The drag starts as soon as your finger moves, or after a short hold.
- **Lift your finger:** the item drops at once.
- A double tap without moving is still a normal double click, and two fingers still scroll.
- A single tap's click waits 0.18 s to see whether you touch again to drag, so dragging from a link or button never opens it first (see Click Delay below).
- Taps within half a second of a key press never start a drag, so a palm brushing the trackpad while you type does nothing.

## Settings

Click the menu bar icon:

- **Click Delay**: Off, 0.12 s, **0.18 s** (default) or 0.25 s. Like on Windows, the click from a single tap waits this long to see whether you touch again to drag. If you drag, the click is never sent; if you don't, it goes through. The second touch must come within the same time to start a drag, so a shorter delay means snappier clicks but a quicker second touch. Double clicks and physical presses are never delayed. With Click Delay off, taps click at once and the second-touch window comes from Drag Sensitivity.
- **Drag Sensitivity**: how readily a second touch turns into a drag.

| | Second touch within | Lands within (of the trackpad) | Moves before the drag starts | Or holds still for |
| --- | --- | --- | --- | --- |
| Relaxed | 0.35 s | anywhere | 3 pt | 0.25 s |
| **Balanced** (default) | 0.28 s | 35% | 5 pt | 0.30 s |
| Strict: fewest accidental drags | 0.20 s | 18% | 8 pt | 0.45 s |

The "second touch within" column applies when Click Delay is off; otherwise the Click Delay sets it.

To fine-tune from Terminal, set any of these keys; a value you set wins over the preset. Quit and reopen DoubleTapDrag afterwards.

| Key | What it does |
| --- | --- |
| `tapClickDelay` | Click Delay in seconds, `0` for off |
| `tapGap` | Seconds allowed between the tap and the second touch (overrides Click Delay's window) |
| `tapNear` | How close to the tap the second touch must land, as a fraction of the trackpad |
| `dragStartDistance` | Points the pointer must move before the drag starts |
| `holdDelay` | Seconds of holding still before the drag starts anyway |
| `tapMaxDuration` | Longest touch, in seconds, that still counts as a tap (default `0.25`) |
| `tapMaxTravel` | How far a tap may slide, as a fraction of the trackpad (default `0.03`) |
| `typingGuard` | Taps this many seconds after a key press never start a drag (default `0.5`, `0` turns it off) |

```sh
defaults write io.github.mattciao96.doubletapdrag tapGap -float 0.25
```

To go back to the defaults:

```sh
defaults delete io.github.mattciao96.doubletapdrag
```

Run only one tap-and-drag app at a time. Two of them reacting to the same gesture cause stray drags and clicks.

## How it works

- It reads raw finger contacts from Apple's private MultitouchSupport framework. That is the only way to know the exact moment your finger lifts.
- After a tap, when the finger lands again and moves, DoubleTapDrag presses the left button where the finger landed. An event tap then turns pointer moves into drag events.
- The moment the last finger leaves the trackpad, it releases the button.
- A stray tap-to-click right after a drag is dropped, so nothing clicks twice.
- With Click Delay on, macOS's click for a single tap is held back. It is sent when the delay runs out, or dropped if a drag starts. If a second click comes first, the held one is sent before it, so double clicks keep their order.

It uses about 18 MB of memory and no CPU while your fingers are off the trackpad. It never connects to the internet.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh
```

This makes `build/DoubleTapDrag.app` and the two files to attach to a release: `build/DoubleTapDrag.dmg` (the drag-to-Applications installer) and `build/DoubleTapDrag.zip`. The `.dmg` needs [dmgbuild](https://github.com/dmgbuild/dmgbuild) in a private virtual environment, once: `python3 -m venv .venv && .venv/bin/pip install dmgbuild==2.0.0`. 

Builds are signed with a code signing certificate named `DoubleTapDrag Self-Signed` if your keychain has one, so macOS keeps the Accessibility permission from one build to the next. Without it, `build.sh` signs ad hoc and every build has to be allowed in Accessibility again. To make your own certificate once (it stays in your login keychain; `SIGN_ID="Other Name" ./build.sh` picks a different one):

```sh
openssl req -x509 -newkey rsa:3072 -sha256 -days 7300 -nodes -keyout key.pem -out cert.pem \
  -subj "/CN=DoubleTapDrag Self-Signed" -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:temp \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
security import id.p12 -k ~/Library/Keychains/login.keychain-db -P temp -T /usr/bin/codesign
rm key.pem cert.pem id.p12
```

To see what DoubleTapDrag sees:

```sh
build/DoubleTapDrag.app/Contents/MacOS/DoubleTapDrag --monitor
log stream --predicate 'subsystem == "io.github.mattciao96.doubletapdrag"'
```

The first prints raw touches; the second shows each gesture as DoubleTapDrag recognises it, including how long each drag lasted and how far it went, so accidental drags are easy to spot.

To check the gesture logic without touching the trackpad (it plays scripted taps, drags and double taps through it and posts nothing):

```sh
build/DoubleTapDrag.app/Contents/MacOS/DoubleTapDrag --selftest
```

The website is in `site/`, a plain static page.

## Known limits

- Only tested on macOS 27, with a MacBook's built-in trackpad.
- It relies on a private Apple framework, so a macOS update could break it.
- It isn't signed with an Apple Developer ID, hence the Open Anyway step. Releases are signed with the project's own certificate instead, which is enough for macOS to keep the Accessibility permission across updates (from 1.1.1 on).

## Credits

- [LiftDrop](https://github.com/mistamonk/LiftDrop) by mistamonk, another open-source fix for the same delay. DoubleTapDrag borrows two of its ideas: one moment that decides both the click delay and the second-touch window, and ignoring taps right after typing.
- [no-drag-release-delay](https://web.archive.org/web/20210128103216/https://github.com/pravdomil/no-drag-release-delay) by pravdomil, an earlier open-source tool for the macOS drag release delay. It is no longer online; the link is an archived copy.

## License

[MIT](LICENSE)
