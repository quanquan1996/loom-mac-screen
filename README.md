# loom-mac-screen

A Mac's screen as H.264, and its mouse and keyboard, on one TCP port on
loopback (127.0.0.1:5960), for [Loom](https://github.com/EthanLLL/loom)'s
Connect. Loom reaches the port through loom-node — directly over WebRTC when
the networks allow, relayed by Loom otherwise — and knows nothing about video;
the page decodes it with WebCodecs.

> This is a fork of [EthanLLL/loom-mac-screen](https://github.com/EthanLLL/loom-mac-screen),
> whose author wrote the program this builds on. The branch `phone-desktop` adds
> the Mac as a phone, displays to pick from, the clipboard both ways and pacing
> by the viewer. Upstream has no license file, so none is claimed here: its
> code remains its author's.

## The Mac as a phone

| Home | An app | Text | Switcher |
|---|---|---|---|
| ![Home screen](docs/media/home.png) | ![Calculator](docs/media/calculator.png) | ![TextEdit](docs/media/textedit.png) | ![App switcher](docs/media/switcher.png) |

With `--phone`, one app's window at a time goes to a virtual display shaped like
a phone, and the page draws the home screen and the switcher around it. The
Mac's own desktop stays as it is; a window goes back to where it was when the
phone leaves. The messages are at the top of `Sources/loom-mac-screen/Desk.swift`,
the page in [quanquan1996/loom](https://github.com/quanquan1996/loom). Pictures
taken from a real Mac through a phone-sized browser, showing only the system's own apps.

## How it works

- ScreenCaptureKit → VideoToolbox H.264 (real time, low-latency rate control,
  no B-frames, keyframes on request). An idle screen sends nothing.
- The viewer says what its line is (`line` in its settings) and acknowledges
  every frame, which tells how much is queued on the way. While it is, frames
  are dropped before the encoder, so the picture stays sharp and only its rate
  falls. The bit rate goes down a step (20, 12, 6, 3, 1.5 Mbit/s) when that
  leaves too few frames, and up again after a while without a drop. The Mac's
  own network (`lan`) begins at 12, across the internet or a TURN relay
  (`wan`) at 3; round by Loom, or a viewer that doesn't say (`narrow`), stays
  at 1.5. The two highest steps run at 60 frames a second, the rest at 30.
- A screen that has just stopped changing is sent once more, sharper.
- Input as CGEvents, keys by position (`KeyboardEvent.code`), so the Mac's own
  input source makes the text.
- With the lid shut and no monitor, the Mac has no display to show: a
  virtual one is made (CoreGraphics' private `CGVirtualDisplay`, as DeskPad
  and BetterDisplay use), laid out at 1.5 of the viewer's pixels a point,
  for as long as the process runs (never two at once), and the Mac is
  brought out of its dark wake and kept from display sleep while someone
  watches.
- Started by launchd when something connects (socket activation), gone 5 s
  after the last viewer, which is what takes the virtual display away.

The protocol is in `Sources/loom-mac-screen/Wire.swift`.

## Install

On the Mac, with Xcode and an Apple Development identity in the keychain:

```sh
./install.sh
```

It builds (`./build.sh`), wraps the binary as `LoomMacScreen.app` signed with
that identity, puts it in `~/Applications`, and loads the LaunchAgent
`cloud.loom.mac-screen`. The stable signature is what lets macOS keep its
grants across rebuilds. A second LaunchAgent, `cloud.loom.mac-phone` (port 5961),
is the phone's desktop. Grant it once in System Settings → Privacy & Security:
Screen & System Audio Recording, and Accessibility.

Another Mac (Apple silicon, macOS 14 or later) needs no Xcode: copy it
`build/LoomMacScreen.app` and `install.sh`, and run

```sh
./install.sh LoomMacScreen.app
```

The app is signed for development, not notarized, so copy it in a way that
leaves no quarantine mark (loom-node, scp); a downloaded copy is stopped by
Gatekeeper.

Logs: `~/Library/Logs/loom-mac-screen.log` and `loom-mac-phone.log`.
