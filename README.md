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

macOS 13 or later. Homebrew, Xcode, Git, Rust, and [SelfControl](https://github.com/SelfControlApp/selfcontrol) are not required.

```sh
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

That downloads a prebuilt app, puts it in the menu bar, and starts it at login. macOS will ask for an administrator password the first time you start a block.

To send Focus to someone else, send them that command. They can paste it into Terminal.

### Updates

Run the same install command again, or choose **Settings → Check for updates**. Focus also looks for a new GitHub release about once a day.

### Zip

A signed-in GitHub download is at [Releases](https://github.com/advayc/focus/releases/latest). Unzip it and double-click **Install Focus.command**. If macOS refuses to open the command file, the curl installer above is the reliable path.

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

1. Open Focus from the menu bar. In **Settings → Edit blocklist**, add websites and apps to block.
2. Choose a duration, start the block, and name your session. macOS will ask for an administrator password to install the blocking rules.
3. Use **Statistics** and **Groups** to review your focus time. Focus Mode also offers optional Spotify controls. The queue can add the current song or a song you already played, and you can reorder Up Next with ⌘↑ and ⌘↓ or a right-click. Reauthorize Spotify once if you signed in before queue editing.

Switch the timer to **Pomodoro** for a dedicated countdown. Start a focus round or choose **Short Break** or **Long Break** to take a standalone break. The default cycle is 25 minutes of focus, a 5-minute short break, and a 15-minute long break after every 4 rounds. Use the display button to switch between digits and a dial. In **Pomodoro settings**, adjust durations and auto-start, or choose and preview the end sound. Focus rounds use regular blocking. Breaks are unblocked.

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
