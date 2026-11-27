---
name: phone-studio
description: Record the iOS simulator and turn it into a polished promo or demo video (iPhone mock-up on a background, zooms, highlights) with PhoneStudio. Use when asked to make a promo video, app demo, or screen recording of an app in the simulator, or to edit a PhoneStudio project.
---

# PhoneStudio

PhoneStudio projects are folders ending in `.phonestudio` that hold the recording and a `project.json` describing the edit. You record with the `studio` CLI, edit `project.json`, check frames, then either render or hand the project to the user in the app.

CLI: `studio`. If it is not on the PATH, run `./build.sh` in the PhoneStudio repo and use `.build/release/studio` from there (the README shows how to link it onto the PATH).

Save projects in `~/Movies/PhoneStudio/<Name>.phonestudio` so they show up in the app's recent list.

## 1. Record

1. Get the app built, installed and sitting on the screen the video should open on. Plan the taps before recording so there are no long pauses.
2. `studio sim start <project>` returns once recording is live.
3. Before each tap, swipe or screen change, run `studio sim mark <project> <what is about to happen>`. This logs the recording time, which is what zooms and highlights are placed against.
4. Drive the simulator with the UI automation tools. Leave about a second after each action so the result is on screen long enough to read.
5. `studio sim stop <project>` finalises `screen.mov` and writes a default `project.json`.

The simulator only produces frames when the screen changes, so a static screen at the very start can make the first mark slightly early. Check with a frame.

## 2. Edit

`studio info <project>` prints the screen size, duration, marks and current JSON. Edit `project.json` directly. Every field except `screen` is optional.

```json
{
  "screen": { "file": "screen.mov" },
  "canvas": { "width": 1080, "height": 1920, "fps": 60 },
  "background": { "kind": "gradient", "colors": ["#4F46E5", "#EC4899"], "angle": 135 },
  "device": { "frame": true, "color": "#3B3B3D", "scale": 0.82, "offsetX": 0, "offsetY": 0, "island": true, "shadow": 0.6 },
  "trim": { "start": 0.5, "end": 12 },
  "zooms": [
    { "start": 2.0, "end": 5.0, "scale": 1.8, "x": 0.5, "y": 0.25, "ease": 0.9 }
  ],
  "highlights": [
    { "start": 2.4, "end": 4.6, "x": 0.05, "y": 0.2, "w": 0.9, "h": 0.1, "style": "spotlight", "dim": 0.65 }
  ]
}
```

- Times are seconds in the recording, before trimming. Use the marks.
- To cut sections out or join other videos on, replace `trim` with `clips`, played in order: `"clips": [{ "start": 0.5, "end": 4 }, { "file": "other.mov", "start": 0, "end": 3 }, { "start": 6 }]`. `file` is left out for the screen recording, and a missing `end` runs to the end of the video. With `clips`, zoom and highlight times (and `studio frame --time`) are seconds on the edited timeline instead; `studio info` lists where each clip lands. The app writes this form once a project has been opened in it.
- `x`, `y`, `w`, `h` are fractions of the phone screen, measured from its top left. To get them from a UI element's frame in points, divide by the screen size in points.
- `background.kind` is `gradient`, `solid` (first colour), `image` (set `image` to a path) or `transparent`. Transparent projects export as `.mov` with an alpha channel; set top-level `"alphaCodec": "prores"` for ProRes 4444 instead of HEVC with alpha.
- `device.color` is the metal band colour. `device.frameImage` swaps the drawn phone for a PNG with a transparent screen area.
- `canvas` common sizes: 1080x1920 (TikTok, Reels), 1080x1350, 1080x1080, 1920x1080.
- A zoom springs toward the point `x`,`y` at `start` and is back out by `end`; `ease` is how long each move takes to settle. `scale` 1.5 to 2 reads well. Start it about 0.3s before the moment it is showing. To move between two areas without zooming out in between, make the second zoom start exactly where the first ends.
- Highlight `style` is `spotlight` (dims the rest), `outline` (border in `color`) or `both`.
- Pick a background that suits the app's own colours.

## 3. Check, then deliver

- `studio frame <project> --time <t> -o <png>` renders one frame. Look at a frame in the middle of every zoom and highlight and fix any that miss their target.
- `studio render <project> -o <mp4>` exports the video.
- `studio render <project> --web -o <mp4>` exports a small file for a web page (720p long side by default; `--size 1920` for sharper). Transparent projects give a `.webm` and a `.mov`.

## Screenshot mock-ups

`studio new <project> --screen <screenshot.png>` makes a mock-up project from an image (take one with `xcrun simctl io booted screenshot`). Background, canvas and device settings work the same; zooms and highlights are ignored. `studio still <project> -o <png|jpg|webp> [--quality 0.85]` exports it. For a set that shares one style, copy the images into the project and list them all in `"screenshots": ["a.png", "b.png"]` (with `screen.file` the first); `studio still -o out.png` then writes `out-1.png`, `out-2.png` and so on.
- `studio open <project>` opens it in the PhoneStudio app so the user can adjust it by hand. The app reloads `project.json` when it changes on disk, so further edits show up live.
