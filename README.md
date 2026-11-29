# Focus

Focus is a macOS menu-bar app that blocks the websites and apps you list, counts down the session, and keeps the history on this Mac. Raycast can read the same history. SelfControl does not need to be installed.

## Use

Open **Settings**, choose **Edit blocklist**, and put one website on each line. Add apps with **Add App**. Pick a duration on the timer and start the block. macOS asks for an administrator password, because the block writes `/etc/hosts` and a packet-filter anchor. When the block starts, name its subject. The menu-bar window shows the countdown, **Statistics**, and **Groups**. Group names, colors, and session edits are shared with Raycast.

The block stays up until the timer ends, including after a restart. Focus has no button that ends a block early. If the Mac is unusable, clear only the Focus rules with:

```sh
sudo /usr/local/libexec/focus-block clear --emergency
```

That command does not disable the packet filter.

### Blocklist

A line is a name (`reddit.com`), a name and port (`news.ycombinator.com:443`), an address (`1.2.3.4`), or an address with a mask (`192.168.1.1/24`). A mask can include a port (`1.2.3.4/24:80`). `http://`, a user and password, and a path are removed, so `http://mysite.com/a/b#cool` becomes `mysite.com`. A leading `*` is removed. `*:80` means port 80 on every host. Loopback addresses and `localhost` are refused. An empty allowlist is refused, because it would block every connection.

**Also block www and known related names** adds `www.` or removes a leading `www.`. `twitter.com` also adds `api.twitter.com`. `netflix.com` also adds `nflxext.com`, `assets.nflxext.com`, and `codex.nflxext.com`. `facebook.com` adds Facebook's published address ranges. Names for Google, YouTube, Picasa, SketchUp, Blogger, and Blogspot are written to the hosts file and are not resolved, so a shared Google address is left alone. In allowlist mode those names use a fixed 2021 Google range list instead. One invalid prefix length from that list, `/240`, is skipped.

In block mode, each plain name (no address, no port) is written as `0.0.0.0` and `::` between `# BEGIN FOCUS BLOCK` and `# END FOCUS BLOCK` in `/etc/hosts`. The same section is copied into a VPN hosts file when one of these already exists: `/etc/pulse-hosts.bak`, `/etc/jnpr-pulse-hosts.bak`, `/etc/pulse.hosts.bak`, `/etc/jnpr-nc-hosts.bak`, `/etc/hosts.ac`. Resolved addresses, typed IPv4 addresses, and typed IPv6 addresses become packet-filter rules in `/etc/pf.anchors/local.focus`. The anchor is loaded from the end of `/etc/pf.conf`, between `# BEGIN FOCUS ANCHOR` and `# END FOCUS ANCHOR`. A typed IPv6 address is blocked in the packet filter and is not written to the hosts file. A mask is applied only when it fits the address family.

Allowlist mode leaves the hosts file unchanged. It blocks outbound TCP and UDP, then passes the allowed addresses, DNS (TCP and UDP 53), NTP (UDP 123), DHCP (67 and 68), and mDNS (5353). **Keep local network access** also passes private IPv4, link-local addresses, and unique-local IPv6. That switch is on by default. The first time an allowlist block is installed, existing connections are flushed once. Later checks do not flush them again.

Apps are quit, not firewalled. Focus asks the app to quit, waits briefly, then force-quits it if it is still running. The helper does this about every two seconds, and the daemon does it on its own timer. Finder, the Dock, WindowServer, loginwindow, SystemUIServer, Spotlight, the security agent, and Focus itself are never quit.

The list is copied into the session when the block starts. Editing the blocklist during a block does not change the block that is already running. **Extend block** adds 1 to 240 minutes. It cannot move the end earlier.

A LaunchDaemon, `local.focus.block`, runs `/usr/local/libexec/focus-block daemon` every 20 seconds. If the hosts marker or the anchor line is missing, it writes them again and resolves the names again. When the timer ends, it removes the Focus section from the hosts files, empties the anchor, releases the packet-filter token, and unloads itself.

### Focus Mode and Spotify

Choose **Focus Mode** to expand the timer into a nearly full-screen window with a countdown ring and Spotify below it. Choose **Compact** to return to the small timer. Settings controls whether Spotify appears in Focus Mode.

Click **Connect Spotify** and allow macOS Automation access when prompted. **Open Spotify** works before granting access. Use play/pause, stop and rewind, previous and next track, or drag the timeline to scrub. Pick songs in Spotify itself; the tracker shows and controls what’s already playing. **Lyrics** looks up the current track on LRCLIB, then Musixmatch and PetitLyrics if those are still missing, and displays them in the tracker. Lyrics lookups send the track name, artist, album, and duration only when requested.

**Queue** needs a one-time Spotify Web API sign-in. Create an app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard), add redirect URI `local-controltrack-tracker://spotify-callback`, paste the Client ID into Focus Mode, then sign in. The queue sign-in stays in Focus Ledger on this Mac; playback controls still use the desktop app. The tracker stops checking the player when the window is hidden or you leave Focus Mode.

### Statistics and Calendar

**Statistics** shows stacked bars for the last 7 days or 12 months and an activity grid for the last 4 weeks. Select a day or month to see matching sessions, choose a group to filter, or turn on **Show all dates** to browse older entries. The overview follows the selected time range. Group totals show all recorded focus time.

Use the pencil next to any session to change its group without changing its dates or duration. Renaming a group updates its sessions. Deleting a group keeps its sessions as unassigned.

Click **Schedule** to pick a future study time and duration, or **Export** to send a date range of completed sessions into Apple Calendar. Click the calendar icon on a single completed session to add just that one. Calendar asks you to choose the destination calendar and confirm the import. A scheduled event is a reminder. Start the block from the timer when you are ready.

**Settings** groups Focus, Block, Spotify, and Organization. Export sessions and manage groups are listed there too.

## How the pieces fit

The menu-bar helper is a SwiftUI app. It stores the blocklist at `~/Library/Application Support/Focus Ledger/blocklist.json` and reads `block-status.json` in that same folder. History and groups stay in `sessions.json` there. The helper sends nothing from that folder to a server.

Starting or extending a block runs `focus-block` as root through an administrator prompt. The binary in the app is copied to `/usr/local/libexec/focus-block` so the daemon path stays fixed. The root session file is `/Library/Application Support/Focus/session.json` (mode 600). The helper records a start when it sees that status, usually within two seconds, and follows extensions. It cannot recover a block that started and ended while the helper was stopped.

`blocker/` is the Rust program. Its commands are:

```text
focus-block self-test
focus-block rules --blocklist FILE
focus-block start --request FILE
focus-block extend --request FILE
focus-block clear [--emergency]
focus-block daemon
focus-block status
```

`start`, `extend`, `clear`, and `daemon` exit immediately unless they are root. `rules` prints the hosts lines and packet-filter rules without installing them.

The first time `blocklist.json` is missing, Focus copies a nonempty SelfControl list from the `org.eyebeam.SelfControl` preferences, including whether that list was an allowlist. After the file exists, Focus does not read SelfControl.

Focus never runs `pfctl -d`. It does not replace an empty `/etc/pf.conf`. A blocklist kills connections only for the concrete blocked addresses, and it stops after 400. The token from `pfctl -E` is stored with the session and released with `pfctl -X` when the block ends. If installing the daemon fails after the rules were written, the start is rolled back.

## Setup

The helper needs macOS and the Apple command-line developer tools. The blocker needs Rust and cargo. Xcode is not required.

```sh
./scripts/install-helper.sh
```

The installer builds `focus-block`, runs `focus-block self-test`, compiles the helper, runs the helper self-test, ad-hoc signs the app, and registers the LaunchAgent `local.focusledger.tracker`. If the new helper does not start, the previous app and agent are restored. The app bundle is still named `SelfControl Tracker Helper.app` so an existing LaunchAgent keeps its path. The name in the window is Focus.

For Raycast, install Raycast, Node.js 22.14 or later, and npm, then run:

```sh
npm install
npm run dev
```

After `npm run dev` builds the extension, press Ctrl-C. Raycast keeps the extension and may require you to sign in for development commands. Raycast can also start the helper if its LaunchAgent is registered. **Open Focus** asks the helper to show its window.

To stop tracking until the next login, run `launchctl bootout gui/$(id -u)/local.focusledger.tracker`. To start it again, run `launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/local.focusledger.tracker.plist"`.

## Tests

Run `npm test`, `npm run typecheck`, and `npm run build` for the extension. Run `cargo test --manifest-path blocker/Cargo.toml` for the blocker. `scripts/install-helper.sh` runs both self-tests before it signs the app. These tests do not start a real block.

GitHub Actions runs the same checks on each push and pull request. The `focus-block` job tests the blocker and builds the release CLI, then runs `focus-block self-test`. The helper job compiles every Swift file with the installer flags and runs `--self-test`. The Raycast job runs `npm ci`, the tests, the typecheck, and `ray build -e dist`. None of those jobs install a block.

## License

GPL-3.0-or-later; see [LICENSE](LICENSE). The icon comes from the [SelfControl source repository](https://github.com/SelfControlApp/selfcontrol). The blocker reimplements the hosts-file and packet-filter anchor approach from that project, which is also GPL-3.0. Focus is independent of SelfControl and Raycast.
