# Focus

Focus is a macOS menu bar app that blocks distracting websites and apps during timed focus sessions. Use a countdown or Pomodoro timer, organize sessions into groups, and review your focus time. Session history stays on your Mac.

[![Focus demo](media/focus-demo.gif)](media/focus-demo.mp4)

## Install

[Download Focus for Mac](https://github.com/advayc/focus/releases/latest/download/Focus.dmg) for macOS 13 or later on Apple silicon or Intel. Open the disk image, drag Focus into Applications, then open Focus. This build is ad-hoc signed. See the [first-open instructions](https://focus.advay.ca/#install) if macOS can’t verify the developer.

You can also install from Terminal.

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

## Get started

1. Open Focus from the menu bar and select **Edit blocklist** to add websites and apps.
2. Choose **Block** or **Pomodoro** and start a session. Focus needs administrator access to apply website blocks.
3. Open **Statistics** to review your focus time. Focus Mode also has optional Spotify and Apple Music controls.

[GPL-3.0-or-later](LICENSE) · Icon from [SelfControl](https://github.com/SelfControlApp/selfcontrol)
