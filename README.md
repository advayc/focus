# Focus

Focus is a macOS menu-bar app that blocks distracting websites and apps while you work. Set a timer, name your session, and see your progress over time. Your history stays on your Mac; Raycast integration is optional.

![Focus demo](media/focus-demo.gif)

## Install

You need macOS 13 or later, Apple command-line developer tools, and [Rust and Cargo](https://rustup.rs/). Xcode and SelfControl are not required.

```sh
git clone https://github.com/advayc/focus.git
cd focus
./scripts/install-helper.sh
```

Focus starts from the menu bar and runs at login.

## Get started

1. Open Focus from the menu bar. In **Settings → Edit blocklist**, add websites and apps to block.
2. Choose a duration, start the block, and name your session. macOS will ask for an administrator password to install the blocking rules.
3. Use **Statistics** and **Groups** to review your focus time. Focus Mode also offers optional Spotify controls.

Focus blocks websites using macOS hosts and packet-filter rules and closes blocked apps during the session. The block survives a restart and ends when the timer expires; it cannot be stopped early from the app. You can extend it if you need more time.

## Optional: Raycast

With [Raycast](https://www.raycast.com/), Node.js 22.14 or later, and npm installed, run:

```sh
npm install
npm run dev
```

Once the extension builds, press Ctrl-C. Use Raycast to open Focus and view the same sessions, statistics, and groups.

## License

[GPL-3.0-or-later](LICENSE). The icon comes from [SelfControl](https://github.com/SelfControlApp/selfcontrol); Focus is independent of SelfControl and Raycast.
