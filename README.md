# Script Reader

A teleprompter and recorder for making demo and talking-head videos on macOS, in one app.

- **Script panel**: floats over everything, listens to you read, highlights the word you are on
  and scrolls by itself. It is left out of screen recordings.
- **Recorder**: records your camera, your screen, or your screen with your camera in a corner,
  for as long as you like. Nothing leaves this Mac.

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

Hover the panel for its toolbar: text size, opacity, cues on/off, open, paste, edit, quit.
Clicking the Dock icon brings back the Studio and the panel.

### Script formats

- **Plain text / Markdown.** `# Headings` and `[anything in square brackets]` are shown but never
  tracked, so use brackets for stage directions: `[click Run]`.
- **Narration tables** from the `video-script` skill (`| Beat | Narration | On screen |`): the
  narration column is read, beats become headings, on-screen notes become cues.
- **demo-studio `script.json`**: each segment's `text` is read, its `action` becomes a cue.
- Word / RTF documents.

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

The app is ad-hoc signed, and macOS ties those grants to the signature, so **a rebuild can make it
ask again**. If it stops hearing or seeing you after a rebuild:
`tccutil reset All local.scriptreader`, then relaunch. Signing with a real identity avoids this:
`CODESIGN_IDENTITY="Apple Development: ..." ./build.sh`.

## Settings without UI

```
defaults write local.scriptreader countdownSeconds -int 0   # 0-10, default 3
defaults write local.scriptreader recordingFPS -int 60      # screen recordings, default 30
defaults write local.scriptreader cameraCodec h264          # camera recordings, default HEVC
defaults write local.scriptreader mirrorCamera -bool false  # camera bubble / preview, default mirrored
defaults write local.scriptreader locale en-GB              # recognition language
```

The microphone picker in the Studio applies to recordings; voice tracking listens on the system's
default input.

## How it is built

| File | |
|---|---|
| `ScriptModel.swift`, `Tracker.swift` | script parsing and the voice-to-position alignment (unit-tested by `./build.sh test`) |
| `SpeechEngine.swift` | on-device recognition, restarted as needed for long sessions |
| `PrompterView.swift`, `PrompterController.swift` | the floating panel |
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

With any of these flags nothing is read from or written to the app's saved settings.
