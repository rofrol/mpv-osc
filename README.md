# mpv-osc

A draggable on-screen controller for mpv, with
[thumbfast](https://github.com/po5/thumbfast) thumbnails, in four looks:
IINA-like (the default), one after
[uosc](https://github.com/tomasklaen/uosc), and that one with slightly rounded or square corners. Tested with mpv 0.42
on macOS. On Windows the panel position is not saved reliably.

![The panel over the Big Buck Bunny trailer](docs/screenshots/panel.jpg)

Screenshot: [Big Buck Bunny](https://peach.blender.org/), © Blender Foundation,
[CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

## Install

The commands below are for macOS and Linux.

Needs mpv (`brew install mpv` on macOS).

1. Get the script:

   ```sh
   git clone https://github.com/rofrol/mpv-osc.git ~/personal_projects/mpv-osc
   mkdir -p ~/.config/mpv/scripts
   ln -s ~/personal_projects/mpv-osc/iina-osc.lua ~/.config/mpv/scripts/
   ```

2. Get thumbfast, for the thumbnails (optional). Skip this if you already have
   `thumbfast.lua`, the command would overwrite it:

   ```sh
   curl -fLo ~/.config/mpv/scripts/thumbfast.lua \
       https://raw.githubusercontent.com/po5/thumbfast/330d25ff55c749046051370a2afe5cd045e8f9fe/thumbfast.lua
   ```

3. Remove other OSC scripts from `~/.config/mpv/scripts/` (for example a custom
   `osc.lua`), or two controllers are shown. The built-in OSC is turned off by
   this script.

To update, run `git -C ~/personal_projects/mpv-osc pull`.

To try it without changing your configuration, from the cloned directory (leave out the second
`--script` if you skipped thumbfast):

```sh
mpv --no-config --osc=no --script="$PWD/iina-osc.lua" \
    --script="$HOME/.config/mpv/scripts/thumbfast.lua" film.mkv
```

(The panel position and the chosen style are not saved with `--no-config`.)

The controller has the same size windowed and in fullscreen; change it with `scale`.

On HDR video with an mpv built without the `zscale` filter (Homebrew 0.42),
thumbfast shows `ERROR! cannot create mpv subprocess` once and then works
without tone mapping. Set `tone_mapping=no` in `script-opts/thumbfast.conf`, or
pass `--script-opts=thumbfast-tone_mapping=no`, to avoid the message.

## Styles

The palette button goes through the four looks, `iina`, `uosc`, `soft` and
`square`; the choice is remembered and wins over the `style` option. Without a
choice, `style=` in the options, or `--script-opts=iina-osc-style=soft`, picks
one. All four are the same floating panel with the same behaviour. The uosc one
has small corners, a tall timeline with a thin position line, chapter marks
inside it, and previous and next buttons in place of the 10 s arrows. It borrows
only the look of uosc. The soft one is the uosc one with the corners of the panel,
volume slider and tooltips half as round and the square one's sharp icons; the
square one has no rounded corner at all.

## Use

- Drag the panel by its background. Double-click the background to reset it.
- In the IINA look the rewind and forward arrows seek 10 s; right-click goes to
  the previous or next playlist item.
- The chapter marks show while the pointer is at the timeline.
- The mouse wheel seeks over the timeline and changes volume over the volume
  slider.
- In the IINA look, click the right-hand time to switch between duration and
  remaining time; the uosc look shows the remaining time.
- The right-hand buttons pick the audio track, the subtitle track, the second
  subtitle track (the button with "2") and the playlist item, and toggle fullscreen.

## Options

`~/.config/mpv/script-opts/iina-osc.conf`:

```
style=iina
scale=1
hide_timeout=1.5
seek_step=10
bg_alpha=40
fade_duration=0.2
```

## Test

```sh
luajit tests/test.lua
```
