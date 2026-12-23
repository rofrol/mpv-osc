# mpv-osc

A draggable on-screen controller for mpv, with
[thumbfast](https://github.com/po5/thumbfast) thumbnails, with the look of
[uosc](https://github.com/tomasklaen/uosc). Tested with mpv 0.42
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

(The panel position is not saved with `--no-config`.)

The controller has the same size windowed and in fullscreen; change it with `scale`.

On HDR video with an mpv built without the `zscale` filter (Homebrew 0.42),
thumbfast shows `ERROR! cannot create mpv subprocess` once and then works
without tone mapping. Set `tone_mapping=no` in `script-opts/thumbfast.conf`, or
pass `--script-opts=thumbfast-tone_mapping=no`, to avoid the message.

## Look

The panel floats over the video: black, with slightly rounded corners, white
icons with rounded frames, and a tall timeline with a red position line and
chapter marks inside it. It borrows only the look of uosc. While the pointer is
at the timeline or seeks, a faint line along its bottom shows where it starts and
ends.

## Use

- Each button says what it does while the pointer is over it.
- Drag the panel by its background. Double-click the background to reset it.
- A vertical volume slider of its own shows with the panel, at the right edge at
  first. It is dragged and reset by its background in the same way, and has a
  mute button; the panel has no volume control of its own.
- The button with the marked line turns on the chapter marks, which then show
  while the pointer is at the timeline. They are off at first, the button grey,
  and the choice is remembered. With two mpv windows open, each saves only what
  was changed in it: the panel's place, the slider's place or this choice.
- A trial: the letter beside the previous button switches how the red line and
  the line along the bottom act on each other (A, B, B2, C, D, E, F). It starts
  at A in every new window.
- The mouse wheel seeks over the timeline and changes volume over the
  vertical slider.
- The large button in the middle plays and pauses; the arrows beside it go to the previous and next
  playlist item. The time on the right is what remains.
- The panel is symmetric around play: the subtitle buttons on its left; audio,
  chapter marks, playlist and fullscreen on its right.
- The buttons pick the audio track, the subtitle track, the second
  subtitle track (the button with "2") and the playlist item, and toggle fullscreen.
- The icon beside them turns both on or off, like the `n` key; EN stands over PL
  as their subtitles do on the screen.
- The PL button shows or hides Polish subtitles at the bottom, the EN button
  English ones at the top; a button is white while its subtitles show, else grey. The `n`
  key does both at once. The languages, which also name the buttons, and the key
  are options.

## Options

`~/.config/mpv/script-opts/iina-osc.conf`:

```
scale=1
hide_timeout=1.5
seek_step=10
bg_alpha=40
fade_duration=0.2
dual_bottom=pl,pol
dual_top=en,eng
dual_key=n
```

`dual_bottom` and `dual_top` list the codes of one language each, as the files
tag their subtitle tracks.

## Test

```sh
luajit tests/test.lua
```
