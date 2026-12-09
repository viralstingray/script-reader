# Script Reader

A teleprompter and recorder for making demo and talking-head videos on macOS, in one app.

- **Script panel**: floats over everything, listens to you read, highlights the word you are on
  and scrolls by itself. It is left out of screen recordings.
- **Recorder**: records your camera, your screen, or your screen with your camera in a corner,
  for as long as you like. Nothing leaves this Mac.
- **Action cues**: a cue in the script can press a key or click a button in the browser when your
  voice reaches it, so a demo is recorded hands-off. Off until you arm them, or until you start
  recording a script that has them.

```
open "/Applications/Script Reader.app"   # or Spotlight / Launchpad
./build.sh                               # build into build/ (see Permissions before doing this casually)
./build.sh run                           # build, then open the built app
./build.sh install                       # quit a running Script Reader and copy the build to /Applications
./build.sh test                          # unit tests: script parser, command parser, firing rules, geometry, tracker
```

`install` copies the existing build without rebuilding (it builds first only if there is none),
and falls back to `~/Applications` when `/Applications` is not writable. `test` starts no app and
touches no microphone or pointer.

Requires macOS 15+ and Xcode's command line tools. Speech is recognised on this Mac where macOS
supports that for the chosen language; where it does not, Apple's speech service is used.

## Recording

Open the app (the Studio window), pick a mode, press **Record**. After a 3-2-1 countdown it runs
until you stop it.

| Mode | What is recorded | File |
|---|---|---|
| **Camera** | Camera + microphone. Park the script panel under the lens and read. | `Camera <date>.mov` |
| **Screen** | One display + microphone. System sound is not recorded. | `Screen <date>.mp4` |
| **Screen + Camera** | The display, with your camera as a round bubble you can drag and resize (right-click it). | `Screen <date>.mp4` |

Stop with any of: **⌃⌥⌘S** from any app, the red timer in the menu bar, the Studio's Stop button,
or the record button on the script panel. Takes are saved to `~/Movies/Script Reader/`
(File › Choose Recordings Folder… to change it, for example to an external drive). Video is HEVC
(camera takes can be switched to H.264, see Settings).

The Studio also picks the camera, the microphone and the display. The display defaults to
**Where the pointer is** when the recording starts. After a take, the Studio can play it or show
it in the Finder.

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

Rough sizes, from short test takes on one MacBook: camera at 720p about 2–4 GB per hour (the app
records 1080p when the camera offers it, which is larger); the built-in Retina display about
1.5–5 GB per hour depending on how much moves on screen.

## The script panel

1. Load a script: drop a file (or dragged text) on the panel, **Open Script…** / **Paste Script**
   in the Studio, or `open -a "Script Reader" path/to/script.md`. The last script is kept in
   `~/Library/Application Support/Script Reader/last-script.txt` and reopened at the next launch.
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

The format is recognised from the content, not the file name.

- **Plain text / Markdown.** `# Headings` and `[anything in square brackets]` are shown but never
  tracked, so use brackets for stage directions: `[click Run]`. A bracket cue with `->` in it
  carries commands: see Action cues. Markdown links and images are not cues.
- **Narration tables** in Markdown, such as `| On screen | You say | do |` or
  `| Beat | Narration | On screen |`. A document that contains one is read **as tables only**:
  every narration table is read in order and all other text (notes, checklists, other tables) is
  left out, so production notes can live in the same file.
  - The spoken column is the one whose header contains `narration`, `voiceover`, `script`,
    `spoken` or `you say`, or is exactly `vo`, `say`, `line`, `lines` or `copy`.
  - A header containing `on screen`, `screen`, `action`, `visual` or `shot` is the note shown as
    a cue. A header containing `beat`, `scene`, `section` or `segment` becomes a heading; without
    one, the `#` heading above the table is used.
  - A column headed exactly `do`, or with `automation` in its name, holds commands (see Action cues).
- **JSON scripts**: an array of segments, or an object holding one under `segments`, `scenes`,
  `beats`, `lines` or `script`. In each segment `text` (or `narration`, `voiceover`, `say`) is
  read, `title` or `beat` becomes a heading, `action` (or `on_screen`, `visual`) becomes a note,
  and `do` holds commands.
- **Word, RTF, OpenDocument and HTML** files are converted to text. Any other file must be UTF-8
  text under 4 MB.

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
| `tab "<text>"` | `tab "Genie explainer"` | switches to the first tab, in any window, whose title or URL contains the text |
| `app "<name>"` | `app "Google Chrome"` | brings an app to the front (name or bundle id), opening it if needed |
| `wait <seconds>` | `wait 0.8` | pauses inside a command list |
| `wait for "<text>" [seconds]` | `wait for "3 sources" 30` | waits until the text is visible in the front tab (20 s unless told otherwise) |

Key names: the arrows, `space`, `return` / `enter`, `tab`, `escape` / `esc`, `delete` /
`backspace`, `pageup`, `pagedown`, `home`, `end`, `f1` to `f12`, letters, digits and punctuation,
with `cmd`, `shift`, `opt` / `alt`, `ctrl`. `xN` repeats a key, `next` or `prev` up to 999 times
(`next x3`). Command names ignore case, and `2s`, `400px` are accepted where a number is.

Targets:

- `"text"`: a visible element in the front browser tab whose text, `aria-label`, `title`,
  `placeholder` or value matches. Add `#2` for the second match: `click "Open" #2`.
- `css "<selector>"`: a CSS selector in the front browser tab. `#2` works here too.
- `at X,Y`: points from the top-left corner of the display being recorded (with no recording
  running, the display chosen in the Studio, or the main one). Works in any app. `scroll to`
  does not take it.

How a text target is matched: case and spacing are ignored; an exact match beats one that starts
with the text, which beats one that only contains it; hidden and disabled elements are skipped;
shadow DOM and same-origin frames are searched, cross-origin frames are not. Password fields are
never read. The page is scrolled to bring the target into view before the pointer moves.

The browser commands (text and CSS targets, `goto`, `tab`, `wait for`) work through Apple events
with **Google Chrome**, which is what they have been tested with. Microsoft Edge and Brave share
Chrome's scripting interface and Arc has code written for it, but none of the three has been run.
The frontmost of these browsers is used, otherwise the first one that is running, Chrome first.
A browser is never launched for you.

- `tab` looks through every window, the front one first, and checks titles before addresses.
  With several windows open, name something only the right tab has (part of its address), or a
  cue can land on a similar tab in another window. It raises that window and the browser.
- `goto` loads the page in the front tab and does not wait for it: follow it with `wait for`.
- `wait for` needs words that are on the page once it has loaded, checked four times a second.

Things to know when writing them:

- Straight and curly quotes both work. A `;` inside quotes does not split commands. A URL that
  contains `;` or a space must be quoted. `open` and `goto` take only `http` and `https`.
- **Square brackets cannot appear inside a bracket cue**, so a selector such as
  `css "[data-test=run]"` has to go in a table's `do` column or the JSON `"do"` (below).
- Inside quotes, `\n`, `\t`, `\"` and `\\` are escapes; `type "a\n"` presses Return.
- There is no command that runs shell code or AppleScript, on purpose: a script file is a macro
  that anyone could hand you.
- If one command in a cue does not parse, the whole cue is switched off, shown struck through in
  red with the reason, and counted when the script loads ("39 cues, 31 with actions, 2 broken").

In the other formats the commands have a place of their own, and the old fields stay plain notes:

- **JSON scripts**: an optional `"do"` on a segment, either one string in the syntax above or an
  array of such strings. `"action"` is always a plain note, arrow or no arrow.
- **Narration tables**: an optional column headed exactly `do`, or with `automation` in its name.
  The on-screen column is always a plain note. In a `do` cell, `<br>` also separates commands,
  backticks around the cell are dropped, and an empty cell or a lone dash means no commands. A
  column headed `do` is only treated as commands if at least one of its cells parses as commands.

### Arming

Actions are **off every time the app starts**, and loading a script never turns them on. Starting a
recording (in any mode) turns them on when the script has action cues, unless you switched them off
by hand. Opening, pasting or editing a script while they are on turns them off.

To record a script that has action cues **without** them: press ⌃⌥⌘A twice before recording (on,
then off, which counts as switching them off by hand), or once after the take has started.

- Turn them on and off with the bolt button on the panel's toolbar, **Arm Actions** in the Studio,
  or **⌃⌥⌘A** from any app. While they are on, the panel shows `⚡︎ ARMED` in its top-left corner.
  The panel's buttons keep working while armed: it lets the mouse through only for the moment a
  pointer command is running (the message shown on arming still says otherwise).
- **⌃⌥⌘A is also the emergency stop**: everything queued is dropped and a pointer on its way
  stops where it is.
- **⌃⌥⌘→** runs the next cue that has not run, without moving the script: for when tracking lags,
  and for rehearsing without reading.
- They stay on when a recording stops, so a long recording can be made in several takes: stop,
  rest, start the next take and carry on reading. Cues that have run do not run again.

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
- Nothing fires by voice while tracking is paused, the editor is open, or actions are off.
  ⌃⌥⌘→ still runs the next cue while tracking is paused.

If a command fails (target not found, covered by something on the page, under the camera bubble
or the Studio window, timed out) the panel says so
(`Cue 7: …`), the cue is marked failed and the rest of that cue is skipped. Later cues still run
and the recording carries on.

### In recordings

The pointer is part of screen recordings (`recordPointer`, below, leaves it out). While a take is
being recorded, every command that runs is written to `<take name>.events.json` beside it. The
file holds `take`, `started` and a list of `events`, each with `t` (seconds since the recording
started), `cue`, `command`, `result` (`ok`, `failed: …`, `cancelled` or `dry`) and `duration`. No
file is written for a take in which nothing ran.

### Recording in several takes

Stop when you need a break (⌃⌥⌘S) and start again: the script stays where you stopped, actions
stay armed, and cues that have already run do not run again. Each take is its own file, to be
joined in the edit.

### Trying a script without touching anything

```
build/Script\ Reader.app/Contents/MacOS/ScriptReader --lint --script demo.md
```

prints every cue, the word it fires before, and what its commands parsed to (or why they did not),
and exits with status 1 if any cue is broken.

### Rehearsing a script against the real pages

`--fire-all` runs every action cue in order without anyone reading. Launch the **installed** app
through `open`, so the clicks use the app's own Accessibility and Automation permissions and not
the terminal's:

```
open -n "/Applications/Script Reader.app" --args --script "$PWD/demo.md" \
     --actions live --fire-all 3 --no-studio --log /tmp/rehearsal.log
grep -E "FAILED|FIRE-ALL" /tmp/rehearsal.log     # FIRE-ALL DONE ok=19 failed=0
```

It takes over the pointer and keyboard until the last cue has run. Have the pages the script
expects open first, in the state the first cue expects. Leave out `--actions live` for a dry run
that only logs. A pass shows that every target and every waited-for text exists; it says nothing
about timing when the cues fire from your voice.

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

The Studio's readiness list asks the browser a trivial question each time it is shown, if
Automation has already been granted; the permission prompt itself appears only on arming.

### Signing, and keeping permissions across rebuilds

macOS ties every grant above to the app's signature. An ad-hoc signature changes with each build,
so **a rebuild of an ad-hoc signed app makes macOS forget the grants**. `build.sh` signs with, in
this order:

1. `$CODESIGN_IDENTITY`, if set (`CODESIGN_IDENTITY="Apple Development: ..." ./build.sh`);
2. a code-signing identity in your keychain named **Script Reader Local Signing**, if there is one;
3. ad-hoc.

A self-signed identity is enough for (2), and it only has to be made once:

```
cd "$(mktemp -d)"
cat > c.cnf <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Script Reader Local Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout k.pem -out c.pem -config c.cnf
/usr/bin/openssl pkcs12 -export -inkey k.pem -in c.pem -name "Script Reader Local Signing" -out id.p12 -passout pass:tmp
security import id.p12 -k ~/Library/Keychains/login.keychain-db -P tmp -T /usr/bin/codesign
security find-identity -p codesigning        # should list "Script Reader Local Signing"
```

The first build signed this way has a new signature, so grant the permissions once more
(`tccutil reset All local.scriptreader`, relaunch, allow each prompt). After that they survive
rebuilds. If signing with the identity fails, `build.sh` falls back to ad-hoc without stopping.

If the app stops hearing or seeing you after a rebuild: `tccutil reset All local.scriptreader`,
then relaunch. For action cues, when arming is refused or nothing happens although the switches
look on: `tccutil reset Accessibility local.scriptreader` and
`tccutil reset AppleEvents local.scriptreader`, then relaunch and arm again.

## Settings without UI

```
defaults write local.scriptreader countdownSeconds -int 0   # 0-10, default 3
defaults write local.scriptreader recordingFPS -int 60      # screen recordings, default 30
defaults write local.scriptreader cameraCodec h264          # camera recordings, default HEVC
defaults write local.scriptreader mirrorCamera -bool false  # camera bubble, default mirrored (the Studio preview always is)
defaults write local.scriptreader locale en-GB              # recognition language, read at launch
defaults write local.scriptreader actionLeadWords -int 1    # words early an action cue fires, 0-5, default 1
defaults write local.scriptreader pointerSpeed -float 1.0   # multiplies pointer travel time (0.5 is twice as fast), 0.1-5
defaults write local.scriptreader pointerStyle glide        # glide (default) or instant: jump and click
defaults write local.scriptreader recordPointer -bool true  # false leaves the pointer out of screen recordings
defaults write local.scriptreader actionFindTimeout -float 3  # seconds click / hover / scroll to wait for their target, 0.2-30
defaults write local.scriptreader verifyPointer -bool true  # check with the page where the pointer is before a click
```

The action settings are read when actions are armed (`recordPointer` when a recording starts).

The microphone picker in the Studio applies to recordings; voice tracking listens on the system's
default input.

## How it is built

| File | |
|---|---|
| `ScriptModel.swift`, `Tracker.swift` | script parsing and the voice-to-position alignment (unit-tested by `./build.sh test`, together with `Actions.swift`) |
| `SpeechEngine.swift` | on-device recognition, restarted as needed for long sessions |
| `PrompterView.swift`, `PrompterController.swift` | the floating panel; the controller also parses the launch flags, writes the log and reads script files |
| `HotKeys.swift` | the global ⌃⌥⌘ shortcuts (Carbon hot keys, which need no Accessibility permission) |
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
  no clicks and quits. `--out` replaces a file already at that path.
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
  `TITLE <title>` and `PASS` if the title contains the text, or `FAIL expected <text>`.
- `--audio-file` with `--actions dry` logs each fire as the transcript reaches it;
  `--audio-realtime` feeds the file at the speed it was spoken, so the times in the log can be
  compared with the audio.
- `Tests/actions-live-test.sh [runs]` is the live check: it serves `Tests/actions-page.html`,
  runs `Tests/actions-demo.md` against it for real and compares the page title. It takes over
  the pointer and keyboard for about 25 seconds a run. It needs `./build.sh` first, Google Chrome
  as the default browser with JavaScript from Apple Events on, Accessibility for the terminal,
  and `python3` (it serves the page on 127.0.0.1:8377).
- `--lead <n>`, `--pointer glide|instant`, `--pointer-speed <x>`, `--no-record-pointer` stand in
  for the action settings, which a self-test run does not read (`actionFindTimeout` and
  `verifyPointer` have no flag).

The action log lines are `ARMED mode=live|dry`, `DISARMED <reason>`, `FIRE cue N: <command>`,
`DONE cue N: <command> (0.84s)`, `FAILED cue N: <command>: <message>`, `CANCELLED cue N: <command>`,
`HOLD cues [..]` and `RELEASE fired [..] rearmed [..]`; N counts every cue in the script from 1.
Every line starts with the system uptime in seconds.

Any of these flags except `--log`, `--cursor`, `--frame`, `--toolbar`, `--capture-visible` and
`--countdown` makes the run a self-test: the last script, window positions, recording choices and
action settings are neither loaded nor saved, the countdown is 0, the main display is recorded,
and starting a recording does not arm actions. A few display settings (text size, opacity, cue
visibility, `locale`, `recordingFPS`, `mirrorCamera`, `cameraCodec`) are still read.
