# ticker

A LED dot-matrix ticker for the macOS menu bar, controlled from the command line. Also handles `milan://` URL schemes for [mi.lan](https://github.com/rhsev/mi.lan).

Notifications can be overlooked. Motion catches the eye. ticker scrolls urgent messages through the menu bar, and the movement is what makes them register. The LED dot-matrix style amplifies this. There is no font pipeline: text is composed from a bitmap table, easy enough to scroll at 20 fps with negligible CPU load.

When a message arrives, the ticker appears in the menu bar and scrolls through all queued messages in sequence. Then it disappears or stays and waits for acknowledgment.

**Quick example**

```bash
ticker --send "HELLO WORLD!"
```

Transparent mode — adapts to your menu bar (default):

![ticker transparent](screenshot_transparent.png)

LED mode with black background:

![ticker demo](demo.gif)

Pill style with a message, the number of unseen messages and a running activity:

![ticker pill](pill.gif)

The pill is a rounded black capsule that leaves the menu bar visible above and below. It opens to the left for a message and closes again afterwards. See [Pill style](#pill-style).

Each character is stored as six 8-bit glyph columns, five pixels wide plus one gap column, derived from the classic Adafruit GFX 5×7 bitmap font. Scrolling advances the canvas by exactly one column per tick, so the animation is pixel-smooth without any font rendering, which keeps CPU load very low. The same bitmap font drives the display and the custom glyph system. Like a real LED matrix display.

For a technical deep-dive see [TECHNICAL.md](TECHNICAL.md).

---

## Requirements

- macOS 13 or later
- Apple Silicon

---

## Installation

With [Homebrew](https://brew.sh), which also installs the `ticker` command:

```bash
brew install --cask rhsev/tap/ticker
open -a Ticker
```

`brew upgrade` quits Ticker and leaves it closed. Open it again afterwards.

Without Homebrew, download the ZIP from the [latest release](https://github.com/rhsev/ticker/releases/latest), unpack it, move `Ticker.app` to `/Applications` and open it. For the `ticker` command, add a link to a directory in your `PATH`:

```bash
sudo ln -sf /Applications/Ticker.app/Contents/MacOS/ticker /usr/local/bin/ticker
```

The app is signed with a Developer ID and notarized by Apple.

The app runs as a menu bar accessory (no Dock icon). It creates a Unix domain socket
at `/tmp/menubar_ticker.sock` and waits for commands.

### Auto-start at login

Add `Ticker.app` under **System Settings → General → Login Items**.

---

## Sending messages

```bash
ticker --send "HELLO WORLD"          # append to queue
ticker --urgent "IMPORTANT"          # jump to front; current message finishes
ticker --very-urgent "STOP PRESS"    # interrupt immediately; resumes after
```

Short aliases: `-s`, `-u`, `-vu`.

### Standby text

Displayed instantly (no scroll), clipped to the visible width, for a fixed duration:

```bash
ticker --standby "OPEN 09:00-17:00" --duration 10
ticker --standby-urgent "CLOSING SOON" --duration 5
ticker --standby-very-urgent "EVACUATE NOW" --duration 30
```

### Display width

```bash
ticker --width 30    # wider
ticker --width 10    # compact (minimum: 5)
```

Width persists until changed. Default is set in the config file.

### Queue control

```bash
ticker --clear           # clear queue and stop current message
ticker --status          # query current state (JSON)
ticker --quit            # quit the app
```

`--status` returns:

```json
{"phase":"scrolling","queue":2,"activities":1}
```

Possible `phase` values: `idle`, `scrolling`, `sticky`, `standby`.

### Recent messages

ticker keeps the messages of the last hour in memory, at most 50. The **Recent** submenu lists them with their arrival time and without control codes. Clicking an entry copies its text. Messages that were dropped from a full queue are listed as well.

A message counts as unseen until the menu is opened or its sticky pause is acknowledged by a click. While there are unseen messages, the idle icon shows a red dot (in the pill style, their number). The list is empty after a restart.

---

## Activities

A script can show that something is running. While an activity runs, the idle icon shows a small 5×5 LED animation in place of the arrow.

```bash
ticker --begin backup --color blue --for 2h   # start
ticker --state backup waiting                 # waiting for the user
ticker --state backup running                 # back to work
ticker --end backup                           # done, shows a green check for 10 s
ticker --end backup --fail                    # failed, shows a red cross for 10 s
```

| State | Animation |
|---|---|
| `running` | Shapes that fade into each other from the centre |
| `waiting` | A question mark that brightens and dims |
| `ok` | A green check |
| `fail` | A red cross that blinks three times; also adds "NAME failed" to Recent |

`--color` takes any LED color and defaults to the base color. With `transparentColor` set to `auto` in the classic style, macOS tints the animation like the rest of the display and the colors are ignored. `--for` sets the deadline as `90s`, `30m` or `2h` (default 30 minutes). An activity that reaches its deadline without `--end` disappears and adds "NAME timed out" to Recent. Beginning a name that already runs restarts it.

With several activities the icon shows one of them, in this order: waiting, failed, done, running. Among equals the latest change wins. The menu lists all activities with their state and running time, and clicking one removes it.

---

## Inline control codes

Control codes are embedded in the message text. They are not displayed.

### Color

```
\c[amber]    orange-amber (default)
\c[green]    terminal green
\c[red]      red
\c[white]    white
\c[yellow]   yellow
\c[black]    black
\c[blue]     blue
\c[]         back to the base color
```

Color applies to all following characters until the next `\c[…]`. Use `\c[]` to return
to the message's base color without hardcoding which one it is — an unknown name does
the same rather than silently picking a color.

In transparent mode these codes only take effect once `transparentColor` is set to a
color — with `auto`, macOS tints the whole display and the colors are ignored.

```bash
ticker --send "STATUS \c[green]OK\c[amber] ALL CLEAR"
ticker --send "\c[red]ERROR \c[white]disk full on \c[yellow]backup-01"
```

### Glyph

```
\g[name]     render a named custom glyph from config
```

```bash
ticker --send "SCORE \g[star] 9999"
ticker --send "I \g[heart] SWIFT"
```

Glyphs are defined in `custom_chars` in the config file (see below).

### Pause

```
\p[N]          pause N seconds when this point reaches the left edge
\p[sticky]     pause until the user clicks the status item
\p[sticky:N]   pause with N blinks before waiting (e.g. \p[sticky:3])
```

The pause triggers when the marker scrolls into the leftmost visible column.
The display then shows the text *after* the marker; the text before it has
already scrolled out. So put a sticky marker at the start of the text you want
held — a marker at the very end holds an empty display:

```bash
ticker --send "\p[sticky:3]BUILD FAILED"    # holds "BUILD FAILED"
ticker --send "BUILD FAILED \p[sticky:3]"   # scrolls past, then holds a blank
```

When `\p[sticky:N]` activates, the display blinks N times to draw attention,
then holds the text until the user clicks.

### Optional shell command on click

An optional shell command runs when the user clicks the sticky item:

```bash
ticker --send "\p[sticky:3]BUILD FAILED" --on-click "open -a Xcode"
ticker --send "DEPLOY DONE \p[3] RESTARTING..."
```

---

## Priority rules

| Flag | Behaviour |
|---|---|
| `--send` / `--standby` | Appended to queue |
| `--urgent` / `--standby-urgent` | Inserted at front; current message finishes first |
| `--very-urgent` / `--standby-very-urgent` | Interrupts immediately; interrupted message is re-queued and replayed |

---

## Context menu

Click the ticker to access:

- **Recent** lists the messages of the last hour. Clicking one copies it.
- Running activities are listed below. Clicking one removes it.
- **Clear queue** — discard all pending messages
- **Pause / Resume** — freeze animation
- **Color** — base color in transparent mode and in the pill style; *Adaptive* leaves the tinting to macOS, which follows light/dark but ignores all colors
- **Pill** switches between the pill and the classic style.
- **Ticker** — toggle the LED display on/off (the app keeps running)
- **Quit**

---

## Configuration

`~/.config/ticker/config.json` — created on first run with defaults:

```json
{
  "tickerEnabled": true,
  "defaultColor": "amber",
  "defaultWidth": 20,
  "scrollSpeed": 0.05,
  "defaultPause": 3.0,
  "transparent": true,
  "transparentColor": "auto",
  "milanPort": 8080,
  "customChars": {}
}
```

| Key | Description |
|---|---|
| `tickerEnabled` | Show the LED display (default `true`). When `false`, messages and activities are rejected with the reply `disabled` — the app keeps running |
| `defaultColor` | LED color: `amber` `green` `red` `white` `yellow` `blue` |
| `defaultWidth` | Visible character columns (default 20) |
| `scrollSpeed` | Seconds per pixel column (default 0.05) |
| `defaultPause` | Seconds to hold when the message is fully visible (default 3) |
| `transparent` | `true` for transparent background with system text color (default `true`) |
| `transparentColor` | Base color in transparent mode: `auto` is adaptive — macOS tints it for light/dark and all colors are ignored. Any other color becomes the base that `\c[…]` can override per message. Also in the menu under **Color** |
| `style` | `pill` for the pill style. Leave it out for the classic full-height strip. Also in the menu under **Pill** |
| `milanPort` | Milan HTTP port for `milan://` URL forwarding (default 8080) |
| `customChars` | Extra glyphs as 6-column bitmaps (see below) |

### Pill style

With `"style": "pill"` the display is a black capsule 22 pt high, the height macOS gives a menu bar item. The LEDs sit on a finer grid (2 pt instead of 3 pt) so all eight rows fit inside. At rest the pill shows the arrow, followed by the number of unseen recent messages if there are any. For a message it grows to the left in six steps (0.3 s at the default speed), and it shrinks back when no other message is waiting. The **Color** menu sets the LED color. *Adaptive* uses `defaultColor`, because the black background leaves nothing for macOS to tint.

The status items to the left move while the pill opens and closes. macOS updates their positions a moment after the width changes, so the pill may jump briefly.

### Milan URL scheme

ticker registers the `milan://` and `ref://` URL schemes. When a link like `milan://hello/World` is opened from any app, ticker forwards it as a GET request to `http://localhost:{milanPort}/hello/World` on [Milan](https://github.com/rhsev/mi.lan). If Milan is not running, the request is silently dropped.

### Custom glyphs

Glyphs are referenced by name via `\g[name]` in messages:

```json
"customChars": {
  "star":  [4, 14, 31, 14, 4, 0],
  "heart": [6, 15, 30, 15, 6, 0]
}
```

Each value is an array of 6 column bytes (8 rows, bit 0 = top row). Column 6 is the
trailing gap — use `0` for normal spacing, or non-zero to connect two glyphs seamlessly
into a wider symbol: `\g[left]\g[right]`.

To design a glyph, create a `.led` file — 8 rows × 6 columns, `X` for lit, `.` for dark:

```
..X...
.XXX..
XXXXX.
.XXX..
..X...
......
......
......
```

Then convert with the included tool:

```bash
bash tools/make_char.sh tools/glyphs/star.led star
# → "star": [4, 14, 31, 14, 4]
```

Example glyphs are in `tools/glyphs/`.

---

## Building from source

```bash
# CLI binary
swift build -c release
# → .build/release/ticker

# App bundle (required for Login Items and URL scheme registration)
bash build-app.sh
# → Ticker.app
```

Requires Xcode Command Line Tools (`xcode-select --install`).

`release.sh` builds the signed and notarized archive for a release. It needs an Apple Developer membership.

---

*Part of a family of plain-text tools — the [profile page](https://github.com/rhsev) has the map.*
