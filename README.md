# Focus

Focus is a macOS menu-bar app that blocks distracting websites and apps while you work. Set a timer, name your session, and see your progress over time. Your history stays on your Mac; Raycast integration is optional.

<p align="center">
  <a href="media/focus-demo.mp4">
    <img src="media/focus-demo.gif" alt="The current Focus timer with Spotify, followed by weekly statistics and the monthly activity calendar" width="900">
  </a>
</p>

<p align="center">
  <a href="media/focus-demo.mp4">Watch the original demo video</a>
</p>

## Install

### Homebrew

On macOS 13 or later:

```sh
brew tap advayc/focus
brew install --HEAD focus
brew services start focus
```

To update, run `brew upgrade --HEAD focus` and `brew services restart focus`.

### One-line installer

For macOS 13 or later with Apple command-line developer tools:

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

This builds the small native helper locally. Rust is installed automatically if `rustup` is available; Xcode and SelfControl are not required.

### Build from source

```sh
git clone https://github.com/advayc/focus.git
cd focus
./scripts/install-helper.sh
```

Focus starts from the menu bar and runs at login.

## Get started

1. Open Focus from the menu bar. In **Settings → Edit blocklist**, add websites and apps to block.
2. Choose a duration, start the block, and name your session. macOS will ask for an administrator password to install the blocking rules.
3. Use **Statistics** and **Groups** to review your focus time. Focus Mode also offers optional Spotify controls. The queue can add the current song or a song you already played, and you can reorder Up Next with ⌘↑ and ⌘↓ or a right-click. Reauthorize Spotify once if you signed in before queue editing.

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
