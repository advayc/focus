# SelfControl Tracker

A macOS companion for [SelfControl](https://selfcontrolapp.com/) with an optional Raycast extension. SelfControl blocks websites; the tracker records your sessions and their subjects on your Mac.

## Use

Start a block from the tracker or SelfControl, then name its subject when prompted. The tracker uses your existing SelfControl blocklist and settings. Open the menu-bar popup to see the countdown, open **Statistics**, or manage **Groups**. Group names, colors, and session edits are shared with Raycast.

### Focus Mode and Spotify

Choose **Focus Mode** to expand the timer into a nearly full-screen window with a countdown ring and Spotify below it. Choose **Compact** to return to the small timer. Settings controls whether Spotify appears in Focus Mode.

Click **Connect Spotify** and allow macOS Automation access when prompted. **Open Spotify** works before granting access. Use play/pause, stop and rewind, previous and next track, or drag the timeline to scrub. Pick songs in Spotify itself; the tracker shows and controls what’s already playing. **Lyrics** looks up the current track on LRCLIB, then Musixmatch and PetitLyrics if those are still missing, and displays them in the tracker. Lyrics lookups send the track name, artist, album, and duration only when requested.

**Queue** needs a one-time Spotify Web API sign-in. Create an app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard), add redirect URI `local-controltrack-tracker://spotify-callback`, paste the Client ID into Focus Mode, then sign in. The queue sign-in stays in Focus Ledger on this Mac; playback controls still use the desktop app. The tracker stops checking the player when the window is hidden or you leave Focus Mode.

### Statistics and Calendar

**Statistics** shows stacked bars for the last 7 days or 12 months and an activity grid for the last 4 weeks. Select a day or month to see matching sessions, choose a group to filter, or turn on **Show all dates** to browse older entries. The overview follows the selected time range. Group totals show all recorded focus time.

Use the pencil next to any session to change its group without changing its dates or duration. Renaming a group updates its sessions. Deleting a group keeps its sessions as unassigned.

Click **Schedule** to pick a future study time and duration, or **Export** to send a date range of completed sessions into Apple Calendar. Click the calendar icon on a single completed session to add just that one. Calendar asks you to choose the destination calendar and confirm the import. A scheduled event is a reminder; start the SelfControl block from the timer when you are ready.

**Settings** groups Focus, SelfControl, Spotify, and Organization. Edit the blocklist or extend an active block from SelfControl (its CLI cannot extend blocks). Export sessions and manage groups are also listed there.

## Setup

The popup needs macOS, SelfControl, and the Apple command-line developer tools. Xcode is not required.

```sh
./scripts/install-helper.sh
```

The installer builds and ad-hoc signs the helper, adds a LaunchAgent, and restores the previous installation if startup fails.

For Raycast, install Raycast, Node.js 22.14 or later, and npm, then run:

```sh
npm install
npm run dev
```

After `npm run dev` builds the extension, press Ctrl-C. Raycast keeps the extension and may require you to sign in for development commands. Raycast can also start the helper if its LaunchAgent is registered.

To stop tracking until the next login, run `launchctl bootout gui/$(id -u)/local.focusledger.tracker`. To start it again, run `launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/local.focusledger.tracker.plist"`.

## Data and tests

History and groups stay in `~/Library/Application Support/Focus Ledger/`; the tracker sends no SelfControl session history to a server, and this repository contains no personal history. SelfControl does not provide a full session history or block start times. The helper records a start when it detects a block, usually within two seconds, and follows timer extensions. It cannot recover blocks missed while it was stopped. SelfControl updates may change its internal settings format.

Run `npm test`, `npm run typecheck`, and `npm run build` to check the extension. `scripts/install-helper.sh` runs a helper self-test. These tests do not start a real block.

## License

GPL-3.0-or-later; see [LICENSE](LICENSE). The icon comes from the [SelfControl source repository](https://github.com/SelfControlApp/selfcontrol). This project is independent of SelfControl and Raycast.
