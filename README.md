# Focus

Focus is a macOS menu-bar app that blocks distracting websites and apps while you work. Set a timer, name your session, and see your progress over time. Your history stays on your Mac; Raycast integration is optional.

<p align="center">
  <a href="media/focus-demo.mp4">
    <img src="media/focus-demo-poster.png" alt="Focus demo showing app and website blocking, Spotify controls, keyboard shortcuts, and weekly statistics" width="900">
  </a>
</p>

<p align="center">
  <a href="media/focus-demo.mp4">Watch the demo video</a>
</p>

## Install

Focus requires macOS 13 or later. With a notarized release, open the DMG, drag Focus.app to Applications, and open it. Focus appears in the menu bar, starts at login, and includes its blocker.

Check the [release notes](https://github.com/advayc/focus/releases/latest) for signing status before downloading. Ad-hoc builds can be rejected by Gatekeeper. Standard first launch requires a notarized build. macOS asks for administrator access when Focus starts applying system-wide website blocks. If Spotify requests Automation access, allow Focus to control Spotify in **System Settings → Privacy & Security → Automation**.

To install from Terminal, copy and run:

```bash
curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
```

Focus 1.3.0 cuts idle CPU by replacing display-link timers with one-second clocks, skipping unchanged block-status reads, scanning blocked windows less often, and dropping the Focus window’s SwiftUI tree when you close it. End-of-session sounds now include the rest of the macOS system catalog, and Settings includes a larger set of built-in dial themes.

In Focus 1.4.0, turn off **Settings → Block → Show Block timer** to keep Pomodoro as the only timer mode. Pomodoro focus rounds still use your blocklist. You can also edit Pomodoro durations directly from the timer.

If Touch ID is enabled for sudo on your Mac, Focus can use it to start or extend a block. Test it under **Settings → Block**. If the setting is missing, add `auth sufficient pam_tid.so` to `/etc/pam.d/sudo_local` to enable Touch ID for sudo. Otherwise, Focus asks for your administrator password. Turn off **Use Touch ID for blocks** in Settings to use the password prompt instead.

### Updates

Focus checks GitHub Releases daily. A notarized update has to be signed by the same developer. An ad-hoc build can install a newer ad-hoc release from this repository after the download matches its checksum, and it can also move up to a notarized build. It waits for an active focus block or Pomodoro break to finish before restarting. Turn automatic installation off in Settings. **Settings → Check for updates** installs a release manually.

**Pause** freezes the block timer or either Pomodoro phase while you step away. A paused block stays on and still cannot be ended early. Resume continues with the same time left. Pausing a break freezes that break's block too.

**Settings → On another device** saves a password and serves a small page on your Wi-Fi, normally `http://<this-mac>:4774`. Your phone or another computer can sign in and see the active session, the last week, and recent blocks. `GET /api/status` shows the phase, the name, and the time left. `GET /api/sessions` shows the recent blocks. Neither includes the blocklist. The password is sent on the local network, so use one you don't use anywhere else. Focus stores only a salted hash. Sharing stays off until a password is saved.

### Early stop approval

Pair Focus with an [approval service](approval/README.md) in **Settings → Stop Approval** before starting a block. During a paired block, **Request Early Stop** emails the configured approver. They can approve or deny in their browser. Focus ends the block after an approval is received, usually within 40 seconds while the Mac is online. An ignored or denied request leaves the block running until its scheduled end.

### Packaging a release

For an update, advance both version fields in `helper/Info.plist` before building. On a build Mac with Apple developer tools, Rust, and an installed Developer ID Application certificate, create a `notarytool` keychain profile using your Apple Developer team's notarization credentials. Set `FOCUS_SIGN_IDENTITY` to the certificate's full name and `FOCUS_NOTARY_PROFILE` to the profile name, then run:

```sh
./scripts/package.sh --notarize
```

This builds and verifies the signed, notarized universal app and disk image. Upload `dist/Focus.dmg`, `dist/Focus.zip`, and `dist/Focus.zip.sha256` together to the matching GitHub release. Tag CI checks the build, and release uploads use the notarized files from the build Mac.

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
3. Use **Statistics** and **Groups** to review your focus time. Focus Mode also offers optional Spotify and Apple Music controls. Lyrics work with either player. The Spotify queue can add the current song or a song you already played, and you can reorder Up Next with ⌘↑ and ⌘↓ or a right-click. Reauthorize Spotify once if you signed in before queue editing.

Choose **Pomodoro** in the timer toolbar for a dedicated countdown. **Pause** holds a focus round or a break. Start a focus round or choose **Short Break** or **Long Break** to take a standalone break. The default cycle is 25 minutes of focus, a 5-minute short break, and a 15-minute long break after every 4 rounds. Use the display button to switch between digits and a dial. In **Pomodoro settings**, adjust durations and auto-start, or choose and preview the end sound (quiet, bright, and classic macOS system sounds). Focus rounds and breaks use the same blocklist. A break stays blocked until it ends. Ending a break early asks for an administrator password to lift the block. A focus round keeps blocking until its own timer ends.

Focus blocks websites using macOS hosts and packet-filter rules and covers blocked app windows across displays during the session. The block survives a restart and ends when the timer expires. Ending a Pomodoro break early is the one place Focus asks to lift a block before that time. A focus round keeps blocking until its timer ends. You can extend a focus round if you need more time.

## Optional: Raycast

With [Raycast](https://www.raycast.com/), Node.js 22.14 or later, and npm installed, run:

```sh
npm install
npm run dev
```

Once the extension builds, press Ctrl-C. Use Raycast to open Focus and view the same sessions, statistics, and groups.

## License

[GPL-3.0-or-later](LICENSE). The icon comes from [SelfControl](https://github.com/SelfControlApp/selfcontrol); Focus is independent of SelfControl and Raycast.
