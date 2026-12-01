# Letterquake — rebrand + re-theme design record (2026-11-29/30)

Status: **approved mockup, not yet implemented in Lua.** Nothing in `Quozzy.codea/` has changed for this yet.
This file lets a fresh session rebuild or port the design without the original chat.

## Files
- `mockups/letterquake.html` — the mockup. Single self-contained file, plain HTML/CSS/JS, no build. Open in a browser. **It is the source of truth for geometry, colors, timings and behavior; read its script before porting anything.** Needs network only for Google Fonts.
- `mockups/letterquake-sketch.png` — the owner's hand-drawn sketch the mockup was built from (1640x2360 original; the mockup's design space is 1390x2000, y-down, matching the sketch as displayed).

## Decisions made
- **New name: Letterquake** (written like that in prose; the title art itself is ALL CAPS: LETTERQUAKE). Replaces Vivaldi-ku / Kotoba / Quozzy as the user-facing brand. The "name split" rule in CLAUDE.md still applies: internal identifiers (target, scheme, bundle id, `Quozzy.codea`) stay `Quozzy` unless the owner says otherwise.
- **Dropped:** the haiku and the seasonal themes/season transitions. One fixed palette (below).
- **Concept:** a fault line (crack) runs down the screen from the Q of the title. The board letters changing is a *quake*.
- **Mockup status per owner:** "excellent"; to go final they need (1) better art for the fault-line background and (2) more precise button looks and behavior. The crack, mountains and button shapes in the mockup are rough placeholders.

## Palette (eyeballed from the sketch; ask for exact values before final)
sky `#80c3e1` · ground `#1e5769` · mountain halo `#6bb2d4` · tick marks `#164a5b` · tile/button face `#70a7d2` with rim `#5b94c2` (inner highlight `#86b5da`) · chalk text `#f4fafd` · change-highlight yellow `#ffd028` (255,208,40 — the game's menu-letter yellow is 255,200,40).

## Fonts (chosen by owner after comparing a dozen)
- Title: **Zilla Slab** 700 (small slab serifs). Everything else (tiles, buttons, labels, toast): **Paytone One**.
- The mockup has pickers for both (Archivo Black, Lilita One, Titan One, Passion One, Unbounded, Syne, Bitter, Arvo, Rokkitt, DM Serif Display, Zilla Slab, Paytone One). Owner's other favorites were Archivo Black and Lilita One.
- Per-font size multipliers live in the `FONTS` array. Codea can't load web fonts: the final needs font files bundled in the Xcode project or text baked to images.
- Text must be crisp, not hand-lettered (the sketch lettering was deliberately NOT kept).

## Screen layout (design space 1390x2000, y-down; Codea is y-up so flip)
- Title LETTERQUAKE: 11 letters on a stepped arc (centers/rotations in the `title` array in the script): descends toward the Q at x~770, y~222, rises on the right. Letters all the same size (a bigger Q read as camel case). No tail/line under the Q.
- Background: sky across the top; dark ground below a jagged mountain silhouette (y~310-440) with a light halo stroke; a light-blue **fault** polygon (`L`/`R` point arrays) running from the Q (x~700-810, y~400) down to a tip at (~535, 1790), meandering and widening; dark tick marks ("ticks") around the crack and mountain tips.
- **Board** (left): square grid rotated -8 deg about (340, 815), footprint ~566px; tiles jittered +-5 deg. Size cycles 4x4 / 5x5 / 6x6 in the same footprint (gap 18/14/12).
- **Dice-minimum display** (right of the fault, around x 945-1285, y 670-975): N tiles of 128px in rows of three, individually rotated (positions in `DICE_POS`). N = minimum word length, cycles 3,4,5,6. Initial word OUTDO.
- "tap to change" hint under each (46px Paytone, tile-blue color): board hint at (300,1180) rot -8; dice hint under the last dice row, rot +9.
- Buttons (tilted rounded rects, tile-blue, straddling the fault): WEEKLY BEST (695,1285, 370x185, rot -14), NEW GAME (882,1522, 350x190, rot 2), REMATCH (995,1808, 400x215, rot 12). Round buttons bottom-left: RECORDS (hamburger icon) at (225,1585) and ABOUT (i icon) at (360,1792), each with a small caps label above. Button *behavior* is NOT specified yet (mockup buttons do nothing).

## Behavior (all implemented in the mockup; mirror it)
**Taps:** board tap -> board size cycles 4->5->6->4 (matches `HaikuMenu.lua` boardSize cycle); dice tap -> min word length cycles 3->4->5->6->3 (matches `MIN_WORD_LEN` cycle, `HaikuMenu.lua` ~1345). Each shows a **toast** (dark pill, yellow text and border, mid-screen, ~1.7s then fades): "NOW PLAYING WITH 5x5 BOARD" / "MINIMUM WORD LENGTH SET TO 4 LETTERS". Each also triggers a quake. Tapping the fault, the panel's QUAKE! button, or Space just quakes.

**Quake (defaults the owner approved: everything shakes, intensity 5, duration 0.6s):**
- Envelope: fast attack (0.1 of duration) then `(1-t)^1.4` decay, scaled by intensity/5. Shake = sum of three sines with per-element random phases (so every tile/letter/button moves independently).
- Per-target amplitudes (px at intensity 5): whole screen 16, fault 12, ground 9, tiles 11, dice 11, buttons 10, corner buttons 7, title = 5 x "Title rattle" slider.
- Fault: shakes, widens (polygon stroke grows up to 16px), tick marks flick.
- Debris: dark/blue chips fly from the crack edges and fall with gravity while the quake is active, plus bursts where tiles break off.
- **Letter changes copy the game** (see `Board.lua` reroll, `REROLL_DIFFICULTY_PERCENT = {easy=10, normal=30, hard=100}`, and `menuFlipTune` in `HaikuMenu.lua`): only that percent of board tiles change (at least 1), each at its own moment (0.1-0.7 of the quake). Default Normal 30%.
- **Avalanche:** a changing tile's old copy shudders ~0.1s then slides off and tumbles away (gravity 2800 px/s^2, random drift/spin) while the new letter is already underneath. Same for the dice display, but ALL dice change in every quake, one after another (0.12-0.67 of the quake), to a different real word of the right length.
- **Yellow:** every newly-changed letter (board and dice) turns yellow with a 1.3x pop (0.35s), holds ~1s, then fades back to chalk over 0.4s.
- **Title disarray:** each quake every title letter rattles hard and settles at a new angle/position, as a random walk from where it was (so the title gets progressively messier), limited by the "Disarray room" slider (owner's pick: **3.5**; angle limit 7 deg x room, x-offset 19 x room, y-offset 14 x room; the Q uses ~1/3 of those so it stays by the crack). Owner likes "Title rattle" at max (default in mockup 10, range to 16). Letters are clamped fully on-screen at all times, including during the shake (`keepX`/`keepY`). A "reset" button restores the sketch positions.

## Mockup control panel (dev aid, not part of the product)
Checkboxes choose what shakes (whole screen, fault, fault widening, ground, tiles, dice, title, buttons, corner buttons, debris, haptic). Presets, difficulty (Easy/Normal/Hard), title and text font pickers, intensity, duration, title rattle, disarray room, and auto-quake. The panel is sticky-pinned beside the mockup on wide windows.

## Port notes / open items
- Codea Lua is y-up, CORNER = bottom-left (see CLAUDE.md). The mockup is y-down; convert every y.
- Obey the Hard Rules in CLAUDE.md: no `setContext` under `clip()`; no UIKit work in objc callbacks; verify on device with `tools/dbg.sh`.
- Old-tile "avalanche" copies and the debris chips are cheap sprites/rects in Codea; the quake is a short timer-driven state, not a new game state.
- Haptics: mockup uses `navigator.vibrate`; on iOS use whatever haptic call the project already has, if any.
- Open for the final: real fault-line art; exact button visuals and behavior; exact palette; whether OUT/DO-style dice letters should flash yellow (they do in the mockup, owner asked for it); what Weekly Best / New Game / Rematch / Records / About do in the new menu relative to the current menu (6-section layout in `HaikuMenu.lua`); launch screen and app icon art (the static launch PNG still says Quozzy); removing the season/haiku code paths; renaming user-facing strings; `CFBundleDisplayName`.
