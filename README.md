# lwe

Animated wallpapers from Wallpaper Engine on Hyprland, one per monitor, with a picker for the Noctalia shell.

`lwe` runs [linux-wallpaperengine](https://github.com/Almamu/linux-wallpaperengine) for you: it starts it, restarts it
when a monitor comes back, remembers your picks and settings, and works around its bugs. The drawing itself is
linux-wallpaperengine's work, not mine.

Personal tool, tested on two PCs of mine. Unofficial, not connected to Wallpaper Engine, no support promised.

![The picker: a strip of slanted wallpaper cards under a toolbar with search, type, sort and colour filters](assets/slices.jpg)

## What it does

- **One wallpaper per monitor**, or one across all of them. Scenes, videos, web items and plain pictures.
- **Survives real life:** a crash, a TV that wakes up late, a monitor that goes away.
- **Picker** with five layouts, search, colour filter, sorting, favourites, timed cycles and each wallpaper's own settings.
  Built for the keyboard: type to search, arrows to move, Enter to set.
- **Settings per wallpaper and per monitor**, checked before use. linux-wallpaperengine ignores a wrong flag without a word.
- **A still picture of every wallpaper**, for your lock screen or for colours with matugen.
- **`lwe suspend`** stops everything and frees the graphics memory, `lwe resume` brings it back.
- **SFW mode** hides items rated Questionable or Mature, also the one on screen.
- **`lwe doctor`** says what is wrong, also which parts of a wallpaper could not be drawn.

## Requirements

- Hyprland, systemd, Python 3.11 or newer with Pillow, ImageMagick, `notify-send`.
- `linux-wallpaperengine` in your `PATH` (AUR: `linux-wallpaperengine-git`).
- Wallpaper Engine from Steam, with the wallpapers you subscribed to.
- Optional: [Noctalia](https://github.com/noctalia-dev/noctalia) 5.8 for the picker, `awww` for plain pictures,
  `ffmpeg` for video previews, `gamescope` for previews drawn off screen.

Tested on CachyOS with an NVIDIA card. The command line works without Noctalia. Other compositors do not work:
`lwe` asks `hyprctl` which monitors are there.

## Install

```sh
git clone https://github.com/Motaphe/lwe && cd lwe
./install.sh             # links into ~/.local/bin, ~/.config/systemd/user and Noctalia's plugin folder
lwe doctor
```

For the picker, turn the plugin on and bind a key to it:

```sh
noctalia msg plugins enable suz/lwe
noctalia msg panel-toggle suz/lwe:panel
```

Keep the folder: the links point into it. `./install.sh --uninstall` takes them away again.

For a monitor that is plugged in or switched on later, let Hyprland call `lwe reconcile` (Lua config):

```lua
local function reconcile() hl.exec_cmd("~/.local/bin/lwe reconcile") end
hl.on("monitor.added", function() hl.timer(reconcile, { timeout = 2000, type = "oneshot" }) end)
hl.on("monitor.removed", reconcile)
```

## Usage

```sh
lwe set 1234567890 -m DP-1      # a Workshop id, a folder or a picture
lwe set random                  # on the focused monitor; skips what you had lately
lwe get
lwe opt 1234567890 fps=60       # this wallpaper only; --defaults for all
lwe prop 1234567890 speed=0.5   # the wallpaper's own settings, `lwe props ID` lists them
lwe shrink 1234567890           # a 4K video as 1080p, saves graphics memory
```

`lwe --help` has the rest, [config.example.toml](config.example.toml) every setting,
[noctalia/README.md](noctalia/README.md) the picker's keys and scripting.

## What it works around

As of linux-wallpaperengine `a0ddce58` (2026-10-30):

| Problem | What lwe does |
|---|---|
| Particles are missing since Wallpaper Engine's December 2026 update ([#761](https://github.com/Almamu/linux-wallpaperengine/issues/761)) | `assets = "patched"`: a copy of the asset files with one header fixed. Steam's files are not touched |
| Video items open an audio stream although they are silent | Points every audio backend at nothing |
| Asks music players for their position on every frame | Gives wallpapers that show no music an empty D-Bus of their own |
| Sometimes saves noise or a black picture as its screenshot | Checks each still and throws bad ones away |
| Keeps running with nothing to draw on after a monitor is gone | Stops it, and starts it when the monitor is back |

## Limits

- Hyprland only.
- A wallpaper linux-wallpaperengine cannot draw stays broken here too.
- Its FPS limit and fullscreen pause count per process, so every monitor has its own process and its own memory use.

## Tests

`python -m unittest discover tests` runs everything against a throwaway home with stub commands. It needs `lua` 5.4 and
does not touch your wallpaper.

## Credits

- The picker began as [W-Engine](https://github.com/noctalia-dev/community-plugins) by TadomiKa-Ari (MIT), see
  [noctalia/LICENSE](noctalia/LICENSE).
- Its look follows [skwd-wall](https://github.com/liixini/skwd-wall) by liixini (MIT). No code is taken from it. If you want
  a complete wallpaper manager with its own renderer, look there first.
- The wallpapers in the screenshots belong to their authors on the Steam Workshop.

## Licence

MIT. Written with Claude Code; tested on my own hardware.
