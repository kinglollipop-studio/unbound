---
name: animate-video
description: Make a video by drawing and animating it yourself, with any model.
---

# Animate a Video

Draw the video as one web page, then turn the page into an MP4. It uses no video model and costs nothing extra.

In the commands below, `SKILL_DIR` is this skill's base directory.

Use this for motion graphics, explainers, titles, diagrams that move, logo stings and painted scenes. For footage that should look filmed, with real people or places, use `generate_video` if it is available. If the person names a video model, use that model.

## 1. Draw the page

Write one HTML file, 1280 by 720 pixels, with everything inside it. Nothing loads from the internet.

- Move things with CSS animations, or define `window.draw(seconds)` for canvas, SVG or WebGL. Both can be used together.
- Time comes only from the animations or from `seconds`. Never use `Date.now()`, `requestAnimationFrame`, timers or unseeded random numbers, because every frame is drawn on its own.
- Set `html, body { margin: 0; width: 1280px; height: 720px; overflow: hidden }`.
- Give animations `both` as fill mode, so that the first and last frames are complete.
- Keep text large, at least 32 pixels, and on screen long enough to read twice.
- Ease movement. Let one thing move at a time, and hold the last image for a second.

## 2. Look at it before you render

```sh
node "SKILL_DIR/render.mjs" page.html check.png --at 0,2,4,5.9
```

This puts those moments in one picture. Open it with the read tool. Fix anything cut off, overlapping, unreadable or empty.

## 3. Render it

```sh
node "SKILL_DIR/render.mjs" page.html "Videos/short-name.mp4" --seconds 6
```

Options: `--fps 30`, `--size 1280x720` (use `720x1280` for an upright video), `--audio sound.wav`. It takes about two seconds for each second of video. Save it in the project's `Videos` folder, and keep the page and test pictures out of the project unless the person wants them.

## 4. Show it

Put it in your reply on a line of its own. Unbound shows it with a play button.

```
![A lighthouse at dusk](Videos/short-name.mp4)
```

Say that it is an animation you drew. If Chrome or ffmpeg is missing, say so and stop. Don't install anything without asking.
