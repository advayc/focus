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

macOS 13 or later. Download [Focus.zip](https://github.com/advayc/focus/releases/latest/download/Focus.zip) or [Focus.dmg](https://github.com/advayc/focus/releases/latest/download/Focus.dmg), then open **Focus.app**.

If macOS says it cannot be opened, right-click Focus.app and choose **Open**. Focus puts itself in the menu bar and starts at login. Homebrew, Xcode, Git, Rust, Terminal, and [SelfControl](https://github.com/SelfControlApp/selfcontrol) are not required.

macOS will ask for an administrator password the first time you start a block.

To send Focus to someone else, send them the zip or the disk image.

### Updates

Choose **Settings → Check for updates**, or download the latest zip and open Focus.app again. Focus also looks for a new GitHub release about once a day.

### Terminal

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

### Homebrew

```sh
brew tap advayc/focus
brew install --HEAD focus
brew services start focus
```

To update, run `brew upgrade --HEAD focus` and `brew services restart focus`.

### Build from source

With Apple command-line developer tools, Git, and Rust:

```sh
git clone https://github.com/advayc/focus.git
cd focus
./scripts/install-helper.sh
```

Or `curl … | bash` with `--from-source` after you have those tools:

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash -s -- --from-source
```

## Get started

1. Open Focus from the menu bar. Use **Edit blocklist** in the timer toolbar to add websites and apps to block in both timer modes.
2. Choose a duration, start the block, and name your session. macOS will ask for an administrator password to install the blocking rules.
3. Use **Statistics** and **Groups** to review your focus time. Focus Mode also offers optional Spotify controls. The queue can add the current song or a song you already played, and you can reorder Up Next with ⌘↑ and ⌘↓ or a right-click. Reauthorize Spotify once if you signed in before queue editing.

Choose **Pomodoro** in the timer toolbar for a dedicated countdown. Start a focus round or choose **Short Break** or **Long Break** to take a standalone break. The default cycle is 25 minutes of focus, a 5-minute short break, and a 15-minute long break after every 4 rounds. Use the display button to switch between digits and a dial. In **Pomodoro settings**, adjust durations and auto-start, or choose and preview the end sound. Focus rounds use regular blocking. Breaks are unblocked.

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
