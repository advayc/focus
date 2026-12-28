# Focus

Focus is a macOS app that blocks distracting websites and apps during timed focus sessions. Use a countdown or Pomodoro timer, organize sessions into groups, and review your focus time. Session history stays on your Mac.

[![Watch the Focus walkthrough](site/poster.jpg)](https://focus.advay.ca/#demo)

## Install

On macOS 13 or later, run this in Terminal on an Apple silicon or Intel Mac.

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

You can also [download Focus for Mac](https://github.com/advayc/focus/releases/latest/download/Focus.dmg) and drag it into Applications. The disk image is ad-hoc signed.

## Get started

1. Open Focus from the Dock or menu bar and select **Edit blocklist** to add websites and apps.
2. Choose **Block** or **Pomodoro** and start a session. Focus needs administrator access to apply website blocks.
3. Open **Statistics** to review your focus time. Focus Mode also has optional Spotify and Apple Music controls.

## Development

Run commands from the repository root. The Mac build needs Apple's command-line tools and Rust. The Raycast extension needs Node.js 22.22.2 or later.

| Component | Source | Build or test |
| --- | --- | --- |
| macOS app | [helper](helper) | `./scripts/package.sh --app-dir .build/local` builds the app and runs its self-tests without installing it. |
| Blocker | [blocker](blocker) | `cargo test --locked --manifest-path blocker/Cargo.toml` |
| Raycast extension | [src](src) and [tests](tests) | `npm ci`, then `npm test && npm run typecheck && npm run build` |
| Landing page | [site](site) | Open [site/index.html](site/index.html) directly. Clipboard access works on HTTPS or localhost. |

[GPL-3.0-or-later](LICENSE) · Icon from [SelfControl](https://github.com/SelfControlApp/selfcontrol)
