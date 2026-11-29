# NotchActivity

**A Dynamic Island–style home for music, timers, and live activities in your MacBook's notch.**

The notch turns into a black island that shows what's happening: the song that's playing in any app, a running timer, your next meeting, a build in progress. Rest the pointer on it and it opens into a card with full controls.

![The expanded Now Playing card](docs/music.png)

## Features

| | |
|---|---|
| ![Compact](docs/compact.png) | **Now Playing from any app.** Music, Spotify, Podcasts, a YouTube tab in Safari or Chrome: whatever macOS is playing shows up with its cover art, a waveform tinted to match, and a scrubber you can drag. Covers come from the app itself when it offers one, or from Apple's music catalog, which also recognizes music videos and YouTube Music in a browser. No setup and no permission prompts. |
| ![Track preview](docs/track-preview.png) | **Track previews.** When the song changes, the island widens for a moment to show the new title and artist. |
| ![Timer with a second activity](docs/timer.png) | **Timers, and more than one thing at once.** A second activity splits off into its own bubble. Click it to swap. |
| ![A message with an Apple Intelligence summary](docs/message.png) | **Messages, as much as you want to see.** New texts drop down from the notch with the sender's name and photo. Choose what shows: the whole message, a summary written on your Mac by Apple Intelligence, the first few words, just the sender, or only "New Message". Rest the pointer on it to read everything; click to open the conversation. Off until you turn it on; needs Full Disk Access. |
| ![Event card](docs/event-card.png) | **Your next meeting.** Fifteen minutes before a calendar event, it appears with a countdown and a Join button for video calls. Off until you turn it on in Settings. |
| ![Charging alert](docs/alert-charging.png) | **System alerts.** Charging, low battery, AirPods and headphones connecting, Silent Mode, and unlocking your Mac. |
| ![An activity from the command line](docs/activity-card.png) | **Live activities from your own scripts.** Anything that can run a command or open a URL can put a progress bar in the notch. See [Automate it](#automate-it). |
| ![Home](docs/home.png) | **Quick actions.** App search with a built-in calculator, Siri, AirDrop (or just drag files to the notch), and timers. |

Hover to open, click to open instantly, swipe with two fingers to move between activities, right-click for everything else.

When an app goes full screen on the notched display, such as a video, a game, or a slideshow, the island disappears until you come back.

## Install

You need a MacBook with a notch, macOS 14 or later, and the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/BoatAngle/NotchActivity.git
cd NotchActivity
make install
```

That builds the app, copies it to `/Applications`, and launches it. A welcome card in the notch walks you through the rest, including opening at login.

![The welcome card](docs/welcome.png)

Because you build it on your own Mac, there is no Gatekeeper warning to click through.

To add the `notch` command to your shell:

```bash
make cli
```

To remove everything:

```bash
make uninstall
```

## Automate it

NotchActivity listens for `notchactivity://` links, and ships a small command-line tool that wraps them. Use whichever fits.

### From a terminal

```bash
# Wrap any command: a spinner while it runs, then a check mark or a cross
notch run -- make build

# A one-off alert
notch alert "Deployed" "v2.1" --icon checkmark.seal.fill --tint green

# A live activity you update yourself
notch start render "Rendering" --subtitle "scene-04.blend" --icon cube.fill --progress 0
notch update render --progress 0.6
notch end render --ok "Rendered"

# Timers and playback
notch timer 25m
notch music next
```

![A finished activity](docs/activity-done.png)

Run `notch help` for the full list. `--icon` takes any [SF Symbol](https://developer.apple.com/sf-symbols/) name; `--tint` takes a color name or `#RRGGBB`.

### From Shortcuts, or any other app

Use the **Open URLs** action (or the equivalent in your tool of choice):

| URL | What it does |
|---|---|
| `notchactivity://activity?id=backup&title=Backing%20Up&icon=externaldrive.fill&progress=0.4` | Start or update an activity. Only the fields you pass change. |
| `notchactivity://activity?id=backup&progress=indeterminate` | Switch it to a spinner. |
| `notchactivity://end?id=backup&status=success&message=Done` | Finish it. `status` is `success` or `failure`; leave it out to remove it quietly. |
| `notchactivity://alert?title=Tea&value=Ready&icon=cup.and.saucer.fill&tint=orange` | Show an alert for a few seconds. |
| `notchactivity://timer?minutes=5` | Start a timer (`seconds=` also works; `action=cancel` stops it). |
| `notchactivity://music?action=toggle` | `toggle`, `next`, or `previous`. |
| `notchactivity://expand`, `collapse`, `search`, `settings` | Drive the island itself. |

Activities also accept `subtitle`, `tint`, `url` (an http or https link, shown as an Open button), and `duration` (seconds until it removes itself).

## Settings

Right-click the island or use the menu bar icon, then choose **Settings…**

- **General:** open at login, open on hover (turn it off to open on click only), hiding while an app is full screen, haptics.
- **Now Playing:** any app or built-in demo tracks, track previews, keeping paused music in the notch (off by default: when music pauses, the notch goes back to empty, and resting the pointer on it brings the track back), forgetting paused music after ten minutes, online artwork.
- **Messages:** how much a message shows (whole message, Apple Intelligence summary, the beginning, sender only, or just "New Message"), showing the whole thing when the pointer rests on it, contact photos, how long it stays, and which messages appear (group chats, people not in your contacts, reactions, while Messages is in front). A **Preview** button shows a sample.
- **Alerts:** each kind can be turned off, and upcoming calendar events. macOS asks for calendar access when you switch that on.

## Privacy

- No analytics, no accounts, nothing phones home.
- **Artwork lookups** are the only network requests. The app downloads the cover the playing app links to (for Apple's apps, from Apple's image server), or, when there's no link and no local cover, asks Apple's public iTunes catalog for one, sending the track's store ID or its artist and title. For a browser tab, that's the video's title and channel. Turn off **Find album artwork online** in Settings and it shows the playing app's icon instead.
- **Calendar** data is read on your Mac and never leaves it.
- **Messages** are read on your Mac from the Messages app's own database, which is why the feature needs Full Disk Access, and names and photos come from Contacts. Summaries are written on your Mac by Apple Intelligence. Nothing about your messages leaves your Mac, and the app's log never records what a message says or who sent it.
- The URL scheme only accepts display data. Links in activities are limited to http and https.

## How it works

The island is a borderless panel pinned to the physical notch and drawn in SwiftUI. It never takes keyboard focus (except while you type in search), and its transparent areas pass clicks through to whatever is underneath. The menu bar icon doubles as a spacer, so the island never sits on top of another app's icon.

Now Playing is the interesting part. macOS keeps a system-wide "now playing" record, but since macOS 15.4 only Apple-signed processes may read it. NotchActivity reads it through `/usr/bin/osascript`, which is one, and sends playback commands directly. That interface is private: if a future macOS update closes it, the app falls back to talking to Music and Spotify over Apple Events, which asks for Automation access once per app.

```
Sources/NotchActivity/
  Geometry.swift         notch location, layout constants, island shape
  Model.swift            presentation state machine, pages, timer
  NowPlaying.swift       system-wide Now Playing, commands, artwork, demo tracks
  SystemMonitors.swift   battery, audio output, mute, screen unlock
  FullScreen.swift       notices full-screen apps so the island can step aside
  CalendarMonitor.swift  next calendar event
  Messages.swift         new texts: Messages database, Contacts, Apple Intelligence summaries
  ExternalAPI.swift      the notchactivity:// URL scheme
  Search.swift           app search and calculator
  Views.swift            every presentation of the island
  Components.swift       artwork, waveform, scrubber, buttons
  SettingsView.swift     the Settings window
  Controller.swift       panel, hover, alerts, AirDrop, menus
Sources/notch/           the command-line tool
```

`make run` builds and launches from `./build` without installing. Logs: `log stream --info --predicate 'subsystem == "com.harrisonbraun.notchactivity"'`.

## Limitations

- It needs a display with a notch. With the lid closed on an external display, the island hides.
- macOS doesn't let third-party apps answer phone calls, read Focus status, or show other apps' Live Activities, so those aren't here.
- Cover images that browsers and Spotify hand to macOS can't be read by other apps. Songs are found in Apple's catalog instead, so a video that isn't music shows the browser's icon.
- Builds are signed ad hoc by default. If you rebuild, macOS may ask again for Calendar or Automation access, and Full Disk Access (for messages) quietly stops working until you switch it off and on again. Set `CODESIGN_IDENTITY` to your own certificate to avoid that: `CODESIGN_IDENTITY="Apple Development: …" make install`.
- Message summaries need a Mac with Apple Intelligence turned on (macOS 26 or later). Without it, the beginning of the message is shown instead.
- Developed and tested on macOS 27 on a 16-inch MacBook Pro. It targets macOS 14 and later, but older versions haven't been tested.

## License

[MIT](LICENSE).

NotchActivity is an independent project and is not affiliated with Apple. Dynamic Island, MacBook, and macOS are trademarks of Apple Inc.
