# clot

![An order page with a box, an arrow, text, two step numbers and a hidden card number drawn on it, above clot's toolbar](docs/hero.png)

A screenshot app for macOS that opens fast and lets you draw, written in [Blood](https://github.com/anomalyco/blood). It is an experiment, and it does nothing else.

- **Fast.** The screen freezes about 50 ms after the hotkey.
- **Draw right there.** Pen, arrow, box, text and step numbers go on the frozen screen, without another window. Everything stays editable until you finish.
- **Hide for real.** The filled box covers what is under it. clot has no blur, since blurred and pixelated text can be recovered.
- **Made for coding agents.** One key saves the picture and copies its path, ready to paste in a terminal.
- **Private.** clot never uses the network.

## Use it

Press **⌘⇧2**. Then drag an area, or click a window.

| Key | Does |
|---|---|
| `Enter` or `⌘C` | copies the picture |
| `⌘Enter` | saves the picture in `~/Pictures/clot` and copies its path |
| `⌘S` | saves the picture and shows it in Finder |
| `Esc` | cancels |
| `V` | selects and moves a shape |
| `P` `A` `B` | pen, arrow, box |
| `T` `N` `H` | text, step number, hide |
| `⌘Z` `⇧⌘Z` | undo, redo |
| `⌫` | deletes the selected shape |

Drag the edges of the area to crop it. A color applies to the selected shape and to the next ones. When you delete a step number, the rest renumber.

## Install

Needs an Apple Silicon Mac with macOS 15.2 or newer, Xcode Command Line Tools and Blood 0.0.21.

```sh
tools/certificate.sh  # once, optional
tools/bundle.sh
open build/clot.app
```

Press ⌘⇧2, allow **Screen Recording** when macOS asks, and open clot again.

macOS ties that permission to the app's signature. `tools/certificate.sh` makes a free certificate in your login keychain, so that the permission survives the next build. Without it, macOS asks again after each build. Each build asks for your password to use the certificate. Choose **Allow**, not **Always Allow**: any program that can sign as clot can also record your screen.

## Speed

`tools/speed.m` presses the hotkey and waits until clot's window is on the screen. clot was opened six times and took three captures of a 3840 × 2160 screen each time. The first capture after opening took about 80 ms, but 577 ms once. The next ones took 35 to 62 ms, with a median of 50 ms. That is one Mac: Apple M4, macOS 27.0.1, December 2026. The time until the display lights up is a little longer, and isn't measured.

Most of it is macOS taking the picture (about 20 ms) and converting its colors (about 10 ms).

## Limits

- One screen at a time: the one the pointer is on.
- Pictures are in sRGB, so the strongest colors of a wide-gamut display get a little weaker.
- The hotkey can't be changed yet.
- No video, scrolling capture, text recognition or uploads.

## Code

| File | Holds |
|---|---|
| `main.blood` | the window and the main loop |
| `state.blood` | what every key and click does |
| `shapes.blood` | the shapes, and how they are drawn on the screen and in the picture |
| `overlay.blood` | the frozen screen, the area and the toolbar |
| `export.blood` | the PNG |
| `mac.blood`, `mac/clot.m` | the menu bar item, the hotkey, the capture and the clipboard |

Run `blood check` and `blood test` after a change.
