# suz/lwe: Wallpaper Engine on Noctalia

Started from W-Engine's panel and widget (TadomiKa-Ari, MIT, see `LICENSE`), driving [`lwe`](../README.md) instead of
launching linux-wallpaperengine itself. `lwe` owns the processes (`lwe@<output>.service`), the state and the settings;
this plugin is a UI over it.

`../install.sh` links it, then `noctalia msg plugins enable suz/lwe`. Needs `~/.local/bin/lwe` and plugin API 60.
After editing `service.luau`, disable and enable the plugin: the file alone does not reload.

## Entries

| Entry | File | Job |
|---|---|---|
| `suz/lwe:panel` | `panel.luau` | The picker: cards or grid, search, filters, multi-select, cycle controls |
| | `forms.luau` | Its global and per-wallpaper settings forms |
| | `model.luau` | Its sorting, filtering and layout maths, no shell calls |
| `suz/lwe:service` | `service.luau` | Runs `lwe` for every action, cycles (wall-clock countdown, survives reloads), retint, status |
| `suz/lwe:widget` | `widget.luau` | Bar glyph that toggles the panel (add it through Noctalia's widget picker) |

Panel and service talk only through `noctalia.state`: `lwe_request` (panel to service) and `lwe_status`
(service to panel).

## Truth lives in lwe

- Current wallpapers: `lwe get --json`, refreshed on load, on output changes and after each action.
- Settings forms: `lwe opt --show` (`base` = built-in < `[defaults]`, `inherited` = what an unset
  per-wallpaper key means, plus every override). Settings set with `lwe opt` or `config.toml` show up here.
- Applying a form: `lwe opt ID --replace-json` / `lwe opt --defaults --replace-json [--clear-overrides]`.

## The picker

The look is skwd-wall's (liixini, MIT): its shapes and proportions, drawn again for Noctalia's plugin UI, no code taken.
The panel is as big as the monitor and see-through; a click beside the cards closes it. Five layouts:

| Layout | What |
|---|---|
| **Slices** (default) | A strip of slanted cards, the selected one wide open |
| **Stage** | One big picture over a filmstrip |
| **Hand** | A fan of cards |
| **Depth** | Cards behind each other |
| **Wall** | Rows of whole pictures, each in its own shape |

A narrow monitor (under 1180 units, so a rotated one) gets two toolbar rows, narrower cards and a 90 % wide wall.

| Key | Does |
|---|---|
| typing | Search: every word must be in the title, a Workshop tag, the type or the collection |
| arrows, wheel, PageUp/PageDown, Home/End | Move (hold to run) |
| Enter | Set it on the monitor in the toolbar; in multi-select mode: mark it |
| Ctrl+Left / Ctrl+Right | Live, Scenes, Videos, Pictures, All |
| Ctrl+Up / Ctrl+Down | Colour filter |
| Ctrl+S | Next sort |
| Ctrl+G | Next layout |
| Ctrl+F, Ctrl+E, Ctrl+I, Ctrl+R | Favorite, settings, details, pick one at random |
| F1 | These keys |
| Esc | Close |

On the cards the first click selects and the second one sets. On the wall one click sets.
"Newest" is the download date. "Recently used" is the `used` map in lwe's state, so picks from the command line
count too.

- **Cycle:** the multi-select button. While one runs, the button is a loop sign and its tooltip says how many and how
  often. A pick by hand stays for one full interval, then the cycle goes on (a notification says so). Only
  "Stop cycle" ends it. Cycle steps, the first one too, leave the theme colours alone.
- **Does not draw properly here:** a scene marked with `lwe library --broken ID` (`--works ID` takes it off).
  `lwe library --render` marks those that give no picture.
- **Pictures** come from `[images].root`. A picture's id is its path; `lwe set` shows it with awww and stops that
  output's unit. **Sharp on this monitor** means the right orientation and at least native size. Exact duplicates
  and unreadable files are hidden. Between two pictures awww plays one of `[images] transition`.
- **Files:** `lwe library --update` and `lwe images --update` write the lists to `~/.cache/lwe/{library,images}.json`
  and the preview cards to `~/.cache/lwe/cards/`, in 40 s slices while the panel is open. Per item: a small card, `.lean.jpg`
  (cut for the slanted cards), `.big.jpg` (fits 1920x1400) and `.glow.png` (the blurred backdrop). The panel reads
  `library.tsv` and `images.tsv`, one line per item.
- **`lwe library --render`** draws scenes with a small author picture once, off screen (headless gamescope, about 2 s and
  750 MB of graphics memory each), and keeps the frame in `~/.cache/lwe/stills/`.
- **Remembered** in the plugin data (`view`): type, sort, layout, collection, size filter and the selected item.
- `noctalia msg panel-open suz/lwe:panel images` opens on Pictures, `live` on Live, `defaults` and `config[:ID]`
  on a form.

## For whoever changes the panel

- A callback has 25 ms of CPU time; three misses in a row switch the plugin off. Hence the `.tsv` files, not the JSON, and
  `slices.luau`, which splits long work over several callbacks.
- `noctalia.focusedOutputName()` still names the old monitor after a plain focus move, so `onOpen` asks `hyprctl`.
- `ui.scroll` reports pixels, not units, and `revealKey` acts once per key: see `reveal` in `panel.luau`.

## Outputs

The output select lists each monitor, **All** (same action on every output) and **Span** (one wallpaper
across every output, left to right: `lwe span ID A,B`, `lwe@span.service`). Span takes a single pick; cycles
are per output.

## Settings the forms expose

Scaling, clamp, layer, media (`auto` gives non-media items a private empty D-Bus), FPS (5 to 240), volume, keep-playing app ids, mute, automute, audio processing,
particles, mouse, parallax, fullscreen pause, pause only for the active window, plus each item's own
properties (bool, slider, color, combo, text input).

## SFW mode

NSFW = Questionable/Mature (project.json `contentrating` or the Steam age tag, cached by lwe).

- **Panel eye button:** a view filter, on by default and back on every time the panel opens. It
  hides NSFW items from the picker only; cycles and the wallpaper on screen are untouched.
- **SFW mode** (`lwe sfw`, or `noctalia msg plugin suz/lwe:service all sfw [on|off|toggle]`):
  hides them everywhere, including cycles, and lwe swaps any on screen for a safe one. While it is on, the
  eye stays shut; clicking it turns SFW mode off.

## Theme colours

`sync_colors` (off) hands the still to Noctalia's palette. Independently, a manual pick on the primary monitor (or every
cycle step with `retint_on_cycle`) runs `[hooks] theme` from `config.toml` with the still in `$LWE_FRAME`.

## Scripting

```sh
noctalia msg plugin suz/lwe:service all apply [OUTPUT=]ID     # OUTPUT may be All or Span
noctalia msg plugin suz/lwe:service all next|stop|cycle-stop [OUTPUT]
noctalia msg plugin suz/lwe:service all request '{"action":"cycle","output":"DP-1","enabled":true,"minutes":15}'
noctalia msg panel-open suz/lwe:panel defaults|config|config:<workshop id>
```

`request` takes any panel request (`apply`, `select`, `cycle`, `stop`, `options`, `defaults`, `status`).

## Tests

`lua tests/picker_test.lua` and `lua tests/service_test.lua` run the panel and the service under plain Lua 5.4 with a stub
shell. `tests/test_lwe.py` one level up runs both.
