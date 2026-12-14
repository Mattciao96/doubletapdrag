<p align="center"><img src="site/icon-512.png" width="128" alt="DoubleTapDrag icon"></p>

# DoubleTapDrag

**Windows-style double tap and drag for your Mac trackpad.** Lift your finger and the item drops right there: no drag lock, no waiting, no extra tap to let go.

**[Download DoubleTapDrag](https://github.com/Mattciao96/doubletapdrag/releases/latest/download/DoubleTapDrag.zip)** | [Website](https://doubletapdrag.pages.dev)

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

1. Download `DoubleTapDrag.zip`, unzip it and move **DoubleTapDrag** to **Applications**.
2. Open it. DoubleTapDrag isn't notarized by Apple, so macOS blocks the first launch: go to **System Settings › Privacy & Security** and click **Open Anyway**.
3. Turn on DoubleTapDrag in **System Settings › Privacy & Security › Accessibility**.
4. In **System Settings › Trackpad**, keep **Tap to click** on. In **Accessibility › Pointer Control › Trackpad Options**, turn off **Use trackpad for dragging**, so macOS's own dragging doesn't compete with DoubleTapDrag.

The hand icon in the menu bar lets you pause DoubleTapDrag, open it at login or quit it.

## Use

- **Double tap and drag:** tap, then put your finger down again and move. The drag starts as soon as your finger moves, or after a short hold.
- **Lift your finger:** the item drops at once.
- A double tap without moving is still a normal double click, and two fingers still scroll.

## Settings

The timing can be changed from Terminal. Quit and reopen DoubleTapDrag afterwards.

| Key | Default | What it does |
| --- | --- | --- |
| `tapGap` | `0.30` | Seconds allowed between the tap and the second touch |
| `tapMaxDuration` | `0.25` | Longest touch, in seconds, that still counts as a tap |
| `tapMaxTravel` | `0.03` | How far a tap may slide, as a fraction of the trackpad |
| `dragStartDistance` | `3` | Points the pointer must move before the drag starts |
| `holdDelay` | `0.25` | Seconds of holding still before the drag starts anyway |

```sh
defaults write io.github.mattciao96.doubletapdrag tapGap -float 0.4
```

To go back to the defaults:

```sh
defaults delete io.github.mattciao96.doubletapdrag
```

## How it works

- It reads raw finger contacts from Apple's private MultitouchSupport framework. That is the only way to know the exact moment your finger lifts.
- After a tap, when the finger lands again and moves, DoubleTapDrag presses the left button where the finger landed. An event tap then turns pointer moves into drag events.
- The moment the last finger leaves the trackpad, it releases the button.
- A stray tap-to-click right after a drag is dropped, so nothing clicks twice.

It uses about 18 MB of memory and no CPU while your fingers are off the trackpad. It never connects to the internet.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh
```

This makes `build/DoubleTapDrag.app` and `build/DoubleTapDrag.zip`, the file to attach to a release. Every build has a new signature, so remove DoubleTapDrag from **Accessibility** and allow it again after rebuilding.

To see what DoubleTapDrag sees:

```sh
build/DoubleTapDrag.app/Contents/MacOS/DoubleTapDrag --monitor
log stream --predicate 'subsystem == "io.github.mattciao96.doubletapdrag"'
```

The first prints raw touches; the second shows each gesture as DoubleTapDrag recognises it.

The website is in `site/`, a plain static page.

## Known limits

- Only tested on macOS 27, with a MacBook's built-in trackpad.
- It relies on a private Apple framework, so a macOS update could break it.
- It isn't signed with an Apple Developer ID, hence the Open Anyway step, and each update needs Accessibility allowed again.

## License

[MIT](LICENSE)
