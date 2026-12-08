# Script Reader

A teleprompter and recorder for making demo and talking-head videos on macOS, in one app.

- **Script panel**: floats over everything, listens to you read, highlights the word you are on
  and scrolls by itself. It is left out of screen recordings.
- **Recorder**: records your camera, your screen, or your screen with your camera in a corner,
  for as long as you like. Nothing leaves this Mac.
- **Action cues**: a cue in the script can press a key or click a button in the browser when your
  voice reaches it, so a demo is recorded hands-off. Off until you arm them.

```
open "/Applications/Script Reader.app"   # or Spotlight / Launchpad
./build.sh                               # rebuild (see Permissions before doing this casually)
./build.sh install                       # copy the built app to /Applications
./build.sh test                          # tracker simulation tests (no app, no microphone)
```

Requires macOS 15+ and Xcode's command line tools. Speech is recognised on-device.

## Recording

Open the app (the Studio window), pick a mode, press **Record**. After a 3-2-1 countdown it runs
until you stop it.

| Mode | What is recorded | File |
|---|---|---|
| **Camera** | Camera + microphone. Park the script panel under the lens and read. | `Camera <date>.mov` |
| **Screen** | One display + microphone. | `Screen <date>.mp4` |
| **Screen + Camera** | The display, with your camera as a round bubble you can drag and resize (right-click it). | `Screen <date>.mp4` |

Stop with any of: **⌃⌥⌘S** from any app, the red timer in the menu bar, the Studio's Stop button,
or the record button on the script panel. Takes are saved to `~/Movies/Script Reader/`
(File › Choose Recordings Folder… to change it, for example to an external drive). Video is HEVC,
audio is AAC.

In the screen modes the Studio window steps aside when recording starts and the app you were in
comes back to the front. Script Reader's own windows (script panel, Studio, countdown, menu bar
timer) are excluded from the capture; the camera bubble is the one exception.

### Recording for a long time

There is no time or file-size limit. What makes that safe:

- **A crash does not cost the take.** Both recorders write fragmented files: the file on disk is
  playable up to the last couple of seconds at every moment. Tested by killing the process
  mid-recording (camera: 10.1 s recovered from an ~11.5 s take; screen: 12.8 s from ~13 s).
- **The Mac stays awake.** Display and system sleep are held off while recording. If the Mac is
  put to sleep anyway (lid closed), the file is closed first.
- **The disk is watched.** A recording will not start with under 2 GB free, warns when about ten
  minutes of space remain at the current rate, and stops itself cleanly with 1 GB left. The
  Studio shows bytes written and roughly how much longer the disk allows.
- **Quitting waits** for the file to be closed.
- **A silent microphone is reported** a few seconds into a take, not discovered afterwards.

Rough sizes, from short test takes on this Mac: camera 720p about 2–4 GB per hour; the built-in
Retina display about 1.5–5 GB per hour depending on how much moves on screen.

## The script panel

1. Load a script: drop a file on the panel, **Open Script…** / **Paste Script** in the Studio, or
   `open -a "Script Reader" demo-output/<name>/script.json`.
2. Press the microphone on the panel (or ⌃⌥⌘L) and start reading.

Words you have said fade out, the sentence you are in is white, the next word has a yellow pill.
Go off script and the highlight waits; skip ahead or re-take a line and it follows after a few words.
Click any word to jump there. Drag the panel anywhere; resize from the edges.

| Shortcut (works from any app) | |
|---|---|
| ⌃⌥⌘ S | start / stop recording |
| ⌃⌥⌘ L | start / pause voice tracking |
| ⌃⌥⌘ ↑ / ↓ | previous / next sentence |
| ⌃⌥⌘ R | back to the top |
| ⌃⌥⌘ H | hide / show the panel |
| ⌃⌥⌘ T | click-through (clicks pass to the app underneath) |
| ⌃⌥⌘ A | arm / disarm action cues (also the emergency stop) |
| ⌃⌥⌘ → | run the next action cue by hand |

Hover the panel for its toolbar: text size, opacity, cues on/off, actions on/off, open, paste,
edit, quit.
Clicking the Dock icon brings back the Studio and the panel.

### Script formats

- **Plain text / Markdown.** `# Headings` and `[anything in square brackets]` are shown but never
  tracked, so use brackets for stage directions: `[click Run]`. A bracket cue with `->` in it
  carries commands: see Action cues.
- **Narration tables** from the `video-script` skill (`| Beat | Narration | On screen |`): the
  narration column is read, beats become headings, on-screen notes become cues.
- **demo-studio `script.json`**: each segment's `text` is read, its `action` becomes a cue.
- Word / RTF documents.

## Action cues

A cue can carry commands: press a key, switch browser tab, move the pointer to a button and click
it, type. They run when your voice reaches the cue, so a demo can be recorded by reading and
nothing else.

A cue becomes an action cue when it contains `->` (`→` and `=>` work too). What is before the
arrow is the note you see; what is after it is one or more commands separated by `;`.

```
[Click 1: who uses it -> key right]
[Open the agent -> tab "Databricks"; click "Finance"]
[-> next]
```

A cue with no arrow is a plain note, exactly as before: `[click Run]` never clicks anything.

| Command | Example | What it does |
|---|---|---|
| `key <combo> [xN]` | `key right` · `key cmd+shift+f` · `key right x3` | presses a key in the frontmost app |
| `next` / `prev` | `next` | short for `key right` / `key left` |
| `type "<text>"` | `type "Why did Q3 revenue drop?"` | types it, at a human pace |
| `click <target>` | `click "3 sources"` | the pointer travels to the target and clicks |
| `double-click <target>` | `double-click "Report"` | the same, two clicks |
| `hover <target>` | `hover "Show generated code"` | the pointer travels there, no click |
| `scroll down\|up <points>` | `scroll down 400` | scrolls under the pointer |
| `scroll to <target>` | `scroll to "Permissions"` | scrolls until the target is centred |
| `open <url>` | `open https://example.com` | opens the page in the default browser |
| `goto <url>` | `goto https://example.com/x` | the front browser tab loads the page |
| `tab "<text>"` | `tab "Genie explainer"` | switches to the first tab whose title or URL contains the text |
| `app "<name>"` | `app "Google Chrome"` | brings an app to the front |
| `wait <seconds>` | `wait 0.8` | pauses inside a command list |
| `wait for "<text>" [seconds]` | `wait for "3 sources" 30` | waits until the text is visible in the front tab (20 s unless told otherwise) |

Key names: the arrows, `space`, `return`, `tab`, `escape`, `delete`, `pageup`, `pagedown`, `home`,
`end`, `f1` to `f12`, letters, digits and punctuation, with `cmd`, `shift`, `opt` / `alt`, `ctrl`.

Targets:

- `"text"`: a visible element in the front browser tab whose text, `aria-label`, `title`,
  `placeholder` or value matches. Add `#2` for the second match: `click "Open" #2`.
- `css "<selector>"`: a CSS selector in the front browser tab.
- `at X,Y`: points from the top-left corner of the display being recorded. Works in any app.

The browser commands (text and CSS targets, `goto`, `tab`, `wait for`) talk to Google Chrome,
Edge, Brave or Arc: the frontmost one, otherwise Chrome.

Things to know when writing them:

- Straight and curly quotes both work. A `;` inside quotes does not split commands. A URL that
  contains `;` or a space must be quoted. `open` and `goto` take only `http` and `https`.
- **Square brackets cannot appear inside a bracket cue**, so a selector such as
  `css "[data-test=run]"` has to go in the JSON `"do"` (below).
- There is no command that runs shell code or AppleScript, on purpose: a script file is a macro
  that anyone could hand you.
- If one command in a cue does not parse, the whole cue is switched off, shown struck through in
  red with the reason, and counted when the script loads ("39 cues, 31 with actions, 2 broken").

In the other formats the commands have a place of their own, and the old fields stay plain notes:

- **demo-studio `script.json`**: an optional `"do"` on a segment, either one string in the syntax
  above or an array of such strings. `"action"` is always a plain note, arrow or no arrow.
- **Narration tables**: an optional column headed exactly `do`, or with `automation` in its name.
  The on-screen column is always a plain note.

### Arming

Actions are **off every time the app starts**, and loading a script never turns them on. Opening,
pasting or editing a script while they are on turns them off.

- Turn them on and off with the bolt button on the panel's toolbar, **Arm Actions** in the Studio,
  or **⌃⌥⌘A** from any app. While they are on, the panel shows `⚡︎ ARMED` in its top-left corner.
- **⌃⌥⌘A is also the emergency stop**: everything queued is dropped and a pointer on its way
  stops where it is.
- **⌃⌥⌘→** runs the next cue that has not run, without moving the script: for when tracking lags,
  and for rehearsing without reading.
- They turn off by themselves when a recording stops.

When a script has action cues the Studio lists what they need: Accessibility, browser automation,
JavaScript from Apple Events (see Permissions), and whether every cue parsed. **Check Again**
re-reads the list.

In the panel a plain note stays cyan and an action cue is violet: dim while actions are off,
bright while it is waiting, white on violet while it runs, green once done, red and underlined if
it failed, red and struck through if it is broken, faint if it was skipped.

### What fires when

- A cue fires as you reach the first spoken word after it, one word early by default
  (`actionLeadWords`), because the recogniser runs a little behind your voice. A cue before the
  first word fires when voice tracking starts at the top.
- Only your voice fires cues, and each fires once. Re-taking a line does not fire it again.
- Moving by hand (clicking a word, ⌃⌥⌘↑ / ↓, ⌃⌥⌘R) fires nothing: cues behind the new position
  are skipped and the ones ahead wait again, so going back to the top makes all of them wait again.
- If tracking jumps more than 12 words at once, the cues it crossed are held for 0.7 s and run
  only if the highlight is still past them. Turning actions on never runs the cues already behind you.
- Hiding cues (the speech-bubble button) does not stop them firing.
- Commands run one at a time, in order; a cue reached while an earlier one is still running waits
  its turn.
- Nothing fires while tracking is paused, the editor is open, or actions are off.

If a command fails (target not found, covered by something, timed out) the panel says so
(`Cue 7: …`), the cue is marked failed and the rest of that cue is skipped. Later cues still run
and the recording carries on.

### In recordings

The pointer is part of screen recordings (`recordPointer`, below, leaves it out). While a take is
being recorded, every command that runs is written to `<take name>.events.json` beside it: seconds
since the recording started, cue number, command, result and how long it took. No file is written
for a take in which nothing ran.

### Trying a script without touching anything

```
build/Script\ Reader.app/Contents/MacOS/ScriptReader --lint --script demo.md
```

prints every cue, the word it fires before, and what its commands parsed to (or why they did not),
and exits with status 1 if any cue is broken.

## Staying out of recordings

1. **Recording with this app**: Script Reader is excluded in the capture filter itself. This does
   not depend on any system flag and is the dependable route.
2. **Recording with something else** (QuickTime, Loom, Zoom, Teams): the panel is marked
   non-shareable (`NSWindow.sharingType = .none`), which asks other recorders to leave it out.
   Verified on macOS 15.3.1 against `screencapture` and a plain ScreenCaptureKit display capture.
   Apple does not guarantee this for other apps' recorders, and there are developer reports of
   ScreenCaptureKit-based recorders capturing such windows on later releases (reported from 15.4).
   **After any macOS update, record five seconds with that recorder and check before trusting it.**

The eye button on the panel turns (2) off if you ever want the panel in someone else's recording.
The Studio window and the camera bubble are ordinary windows and do show up in other recorders.

## Permissions

Asked for the first time each is needed: Microphone and Speech Recognition (voice tracking and
narration), Camera (Camera and Screen + Camera modes), Screen Recording (the screen modes; macOS
makes you quit and reopen the app after granting it, and asks again periodically).

Action cues need more, and only once you arm them:

- **Accessibility** (System Settings › Privacy & Security › Accessibility), to press keys and move
  the pointer. Without it macOS drops those events without a word, so Script Reader refuses to arm
  and says why.
- **Automation** for your browser (System Settings › Privacy & Security › Automation), to ask the
  page where a button is, switch tabs and open pages. macOS asks when actions are armed with a
  script that uses the browser commands.
- In the browser, **View › Developer › Allow JavaScript from Apple Events** (Chrome's name for it)
  has to be on. If it is off, the Studio's readiness list and the failure message say so.

The app is ad-hoc signed, and macOS ties those grants to the signature, so **a rebuild can make it
ask again**. If it stops hearing or seeing you after a rebuild:
`tccutil reset All local.scriptreader`, then relaunch. For action cues after a rebuild, when
arming is refused or nothing happens although the switches look on:
`tccutil reset Accessibility local.scriptreader` and `tccutil reset AppleEvents local.scriptreader`,
then relaunch and arm again. Signing with a real identity avoids this:
`CODESIGN_IDENTITY="Apple Development: ..." ./build.sh`.

## Settings without UI

```
defaults write local.scriptreader countdownSeconds -int 0   # 0-10, default 3
defaults write local.scriptreader recordingFPS -int 60      # screen recordings, default 30
defaults write local.scriptreader cameraCodec h264          # camera recordings, default HEVC
defaults write local.scriptreader mirrorCamera -bool false  # camera bubble / preview, default mirrored
defaults write local.scriptreader locale en-GB              # recognition language
defaults write local.scriptreader actionLeadWords -int 1    # words early an action cue fires, 0-5, default 1
defaults write local.scriptreader pointerSpeed -float 1.0   # multiplies pointer travel time (0.5 is twice as fast)
defaults write local.scriptreader pointerStyle glide        # glide (default) or instant: jump and click
defaults write local.scriptreader recordPointer -bool true  # false leaves the pointer out of screen recordings
defaults write local.scriptreader actionFindTimeout -float 3  # seconds click / hover / scroll to wait for their target
defaults write local.scriptreader verifyPointer -bool true  # check with the page where the pointer is before a click
```

The action settings are read when actions are armed (`recordPointer` when a recording starts).

The microphone picker in the Studio applies to recordings; voice tracking listens on the system's
default input.

## How it is built

| File | |
|---|---|
| `ScriptModel.swift`, `Tracker.swift` | script parsing and the voice-to-position alignment (unit-tested by `./build.sh test`) |
| `SpeechEngine.swift` | on-device recognition, restarted as needed for long sessions |
| `PrompterView.swift`, `PrompterController.swift` | the floating panel |
| `Actions.swift` | action cues: the command parser, the rules for what fires when, pointer and browser geometry (no AppKit) |
| `ActionRunner.swift` | carries out one command: keys, typing, pointer travel, clicks, scrolling |
| `BrowserBridge.swift` | finds elements, switches tabs and navigates in a Chromium-family browser through Apple events |
| `ActionCenter.swift` | arming, the command queue, the readiness list, the log and `events.json` |
| `CameraRecorder.swift` | camera session, camera-only recordings |
| `ScreenRecorder.swift` | screen recordings with this app excluded |
| `Recording.swift` | the recording state machine, camera bubble, countdown, disk and sleep guards |
| `Studio.swift`, `main.swift` | the Studio window, menus, wiring |

Tracking: each partial transcript's last ten words are locally aligned (Smith-Waterman) against the
script around the cursor. Moving on one word needs almost no evidence, skipping ahead needs more
the further it goes, going back needs a clearly matching phrase, and unmatched speech leaves the
cursor alone. Numbers, plurals, small mis-hearings and split compounds ("lake base" for
"Lakebase") are tolerated; names in the script are passed to the recogniser as hints.

## Self-test flags

Run the binary directly (`build/Script Reader.app/Contents/MacOS/ScriptReader`):

- `--script <file> --audio-file <audio> --log <file>` runs audio through the real recogniser and
  logs every cursor move.
- `--mode camera|screen|both --record <seconds> --out <file> --log <file>` makes a recording with
  no clicks and quits.
- `--marker` paints the script panel flat green and `--bubble-test` makes the camera bubble flat
  magenta without opening the camera, so a recording can be checked by sampling colours instead
  of looking at it.
- `--snapshot <png>`, `--studio-snapshot <png>`, `--capture-visible`, `--toolbar`, `--cursor <n>`,
  `--frame x,y,w,h`, `--countdown <n>`, `--no-studio`, `--exit-after <s>`.
- `--lint --script <file>` prints every cue and what it parsed to, without starting the app.
  Exit status 1 if a cue is broken or the file cannot be read.
- `--actions dry|live` starts with actions armed. `dry` logs `FIRE cue N: <command>` and runs
  nothing; it needs no permission.
- `--fire-all [seconds]` fires every action cue in order, each finished before the next, that many
  seconds apart (default 1), logs `FIRE-ALL DONE ok=<n> failed=<m>` and quits, with exit status 1
  if anything failed. It is a dry run unless `--actions live` is given. With
  `--expect-title <text>` a live run then reads the front browser tab's title and logs
  `TITLE <title>` and `PASS`, or `FAIL expected <text>`.
- `--audio-file` with `--actions dry` logs each fire as the transcript reaches it;
  `--audio-realtime` feeds the file at the speed it was spoken, so the times in the log can be
  compared with the audio.
- `Tests/actions-live-test.sh [runs]` is the live check: it serves `Tests/actions-page.html`,
  runs `Tests/actions-demo.md` against it for real and compares the page title. It takes over
  the pointer and keyboard for about 25 seconds a run.
- `--lead <n>`, `--pointer glide|instant`, `--pointer-speed <x>`, `--no-record-pointer` stand in
  for the action settings, which a self-test run does not read.

The action log lines are `ARMED mode=live|dry`, `DISARMED <reason>`, `FIRE cue N: <command>`,
`DONE cue N: <command> (0.84s)`, `FAILED cue N: <command>: <message>`, `CANCELLED cue N: <command>`,
`HOLD cues [..]` and `RELEASE fired [..] rearmed [..]`; N counts every cue in the script from 1.

With any of these flags nothing is read from or written to the app's saved settings.
