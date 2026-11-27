# PhoneStudio

A small Mac app for recording an iPhone and turning it into a demo video: the recording sits inside an iPhone mock-up on a background, with zooms, highlights, a webcam bubble and mic audio. It also makes screenshot mock-ups, and has a command line tool that records the iOS simulator and renders projects without opening the app.

## Requirements

- macOS 15 or later
- Xcode (full Xcode, not just the command line tools)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- Optional: `ffmpeg` for the web exports, and `cwebp` or `ffmpeg` for WebP stills: `brew install ffmpeg webp`

No Apple developer account is needed. The app is signed ad hoc for your own Mac.

## Install

```sh
git clone https://github.com/Joshibbotson/phone-studio.git
cd phone-studio
./build.sh
open build/PhoneStudio.app
```

`build.sh` builds the `studio` CLI into `.build/release/studio` and the app into `build/PhoneStudio.app`. Drag the app into `/Applications` if you want it in Launchpad and Spotlight.

The first time you record, macOS asks for camera and microphone access. Allow both, or the iPhone will not show up as a source.

### Optional: command line shortcuts

Link the launcher and the CLI into a folder on your PATH (this uses `~/.local/bin`; use any folder you like):

```sh
mkdir -p ~/.local/bin
ln -s "$PWD/bin/phoneStudio" ~/.local/bin/phoneStudio
ln -s "$PWD/.build/release/studio" ~/.local/bin/studio
```

- `phoneStudio` rebuilds from the source and opens the app. `phoneStudio path/to/Project.phonestudio` opens a project.
- `studio` is the CLI described under [Command line](#command-line).

## Recording an iPhone

Connect the phone by cable, unlock it, and tap Trust if it asks. Choose New Recording, then pick a camera and microphone if you want them. Each source is saved to its own file in `~/Movies/PhoneStudio/<name>.phonestudio`, so they can be changed independently afterwards. Projects in that folder show up in the app's recent list.

## Editing

- Add Zoom / Add Highlight drops one at the playhead. Drag it on the timeline to move it, drag its ends to resize it.
- With a zoom selected, click the phone screen in the preview to set where it points. With a highlight selected, drag on the phone screen to draw the region.
- The green row on the timeline is the video. Split (⌘B) cuts it at the playhead; click a piece and press ⌫ to remove it, and the rest closes up. Zooms and highlights stay on the footage they were placed on. ⌘Z undoes a cut.
- Add Clip… puts other videos on the timeline, after the selected clip or at the end. Move Earlier / Move Later in the panel on the right reorders a selected clip.
- The panel on the right sets the canvas size, background, phone body and camera bubble, and can remove everything before or after the playhead.
- Background "None" exports a `.mov` with a transparent background (HEVC with alpha, or ProRes 4444).
- "Use Frame Image…" replaces the drawn phone with any PNG that has a transparent screen area. Apple's product bezels from developer.apple.com/design/resources work.
- Zooms are spring-driven: each one settles in over its ease time and is back out by its end. Zooms that touch pan straight from one to the next.

## Screenshot mock-ups

Screenshot Mock-up… on the home screen takes one or more screenshots and puts each in the phone with the same background and phone options as video. Several screenshots become one project that shares its settings: pick one in the strip under the preview, add more with Add, and Export All writes one image per screenshot into a folder. Export as PNG, JPG or WebP. WebP is written with `cwebp` or `ffmpeg` because macOS cannot encode it.

## Exporting for the web

The Export menu has two web options (1080p and 720p on the long side). They render at the smaller size, 30fps, then encode with x264 at a quality target and put the index at the front of the file so it starts playing while it downloads. This needs `ffmpeg`. Audio is dropped unless a microphone was recorded. A transparent project gives two files, a VP9 `.webm` for Chrome, Firefox and Edge and an HEVC `.mov` for Safari:

```html
<video autoplay muted loop playsinline>
  <source src="demo.mov" type='video/quicktime; codecs="hvc1"'>
  <source src="demo.webm" type="video/webm">
</video>
```

## Command line

`studio` records the iOS simulator, renders frames and exports projects without the app. Run it with no arguments for the full command list. A typical simulator recording:

```sh
studio sim start ~/Movies/PhoneStudio/Demo.phonestudio
studio sim mark ~/Movies/PhoneStudio/Demo.phonestudio "open settings"   # before each tap
studio sim stop ~/Movies/PhoneStudio/Demo.phonestudio

studio info   ~/Movies/PhoneStudio/Demo.phonestudio                     # marks, sizes, current project.json
studio frame  ~/Movies/PhoneStudio/Demo.phonestudio --time 3 -o check.png
studio render ~/Movies/PhoneStudio/Demo.phonestudio -o demo.mp4
studio open   ~/Movies/PhoneStudio/Demo.phonestudio                     # finish the edit in the app
```

Each project is a folder with the media files and a `project.json` that describes the edit (background, device, clips, zooms, highlights). You can edit the JSON by hand and the app reloads it live. `skill/SKILL.md` documents every field.

`studio open` finds the app by name, so open `build/PhoneStudio.app` once (or move it to `/Applications`) before using it.

## Claude Code skill

`skill/SKILL.md` is a [Claude Code](https://claude.com/claude-code) skill that uses the CLI to record the simulator and produce promo videos. Put `studio` on your PATH (see above), then install the skill:

```sh
mkdir -p ~/.claude/skills
ln -s "$PWD/skill" ~/.claude/skills/phone-studio
```

Then ask Claude Code for something like "make a promo video of the onboarding flow in the simulator".

## Layout

- `Sources/StudioCore` holds the project format, the frame renderer and export.
- `Sources/studio` is the CLI.
- `App` is the SwiftUI app (recorder and editor).
- `project.yml` generates the Xcode project with XcodeGen, so `PhoneStudio.xcodeproj` is not checked in.
