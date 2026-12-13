---
version: alpha
name: Graphite Query
description: "A research-thread iOS style: near-black graphite canvas with a faint 24pt square grid, light-weight white SF Pro for everything, one italic serif accent word per screen, stacked dark-grey modules with collapsible headers and hairline rules, flat grey chips, outlined fields — and a single teal pill as the only colour."
colors:
  primary: "#22B8CF"
  on-primary: "#0B2A30"
  light:
    canvas: "#F2F2F0"
    grid: "#E4E4E1"
    module: "#FFFFFF"
    chip: "#ECECEA"
    hairline: "#DADAD7"
    outline: "#B9B9B6"
    ink: "#141414"
    text: "#2B2B2B"
    secondary: "#6E6E6E"
    tertiary: "#9A9A9A"
  dark:
    canvas: "#141414"
    grid: "#1E2122"
    module: "#1F1F1F"
    chip: "#2A2C2D"
    hairline: "#2B2B2B"
    outline: "#4A4A4A"
    ink: "#F5F5F3"
    text: "#D9D9D6"
    secondary: "#9A9A97"
    tertiary: "#6A6A68"
typography:
  hero-headline: { fontFamily: SF Pro, fontSize: 40px, fontWeight: 300, lineHeight: 1.08, letterSpacing: -1.2px }
  accent-serif: { fontFamily: New York, fontStyle: italic, fontSize: 44px, fontWeight: 400, lineHeight: 1.0, letterSpacing: -1.6px }
  thread-title: { fontFamily: SF Pro, fontSize: 30px, fontWeight: 300, lineHeight: 1.12, letterSpacing: -0.6px }
  hero-numeral: { fontFamily: SF Pro, fontSize: 72px, fontWeight: 200, lineHeight: 1.0, letterSpacing: -2.5px }
  nav-title: { fontFamily: SF Pro, fontSize: 18px, fontWeight: 400, lineHeight: 1.2 }
  module-head: { fontFamily: SF Pro, fontSize: 16px, fontWeight: 500, lineHeight: 1.25 }
  question: { fontFamily: SF Pro, fontSize: 16px, fontWeight: 500, lineHeight: 1.3 }
  body: { fontFamily: SF Pro, fontSize: 15.5px, fontWeight: 400, lineHeight: 1.45 }
  row-label: { fontFamily: SF Pro, fontSize: 15px, fontWeight: 400, lineHeight: 1.3 }
  chip: { fontFamily: SF Pro, fontSize: 14px, fontWeight: 400, lineHeight: 1.2 }
  meta: { fontFamily: SF Pro, fontSize: 13px, fontWeight: 400, lineHeight: 1.3 }
  mono-index: { fontFamily: SF Mono, fontSize: 12px, fontWeight: 400, lineHeight: 1.2 }
  section-label: { fontFamily: SF Pro, fontSize: 12px, fontWeight: 500, lineHeight: 1.2, letterSpacing: 0.4px }
rounded:
  field: 6px
  chip: 8px
  module: 14px
  pill: 9999px
spacing:
  grid: 24px
  margin: 20px
  module-padding: 18px
  module-gap: 12px
  row-height: 48px
  chip-gap: 8px
  section-gap: 28px
---

# Design System: Graphite Query (iOS)

All dimensions are iOS points (1px = 1pt). Reference device: iPhone 17 Pro (402pt wide). The style describes treatment, not content — the example screens are a trip-planning research assistant.

## 1. Visual Theme & Atmosphere

Graphite Query feels like a quiet research terminal drawn on drafting paper. The canvas is a near-black graphite (`#141414`) carrying a barely-there **24pt square grid** of 0.5pt lines (`#1E2122`, a hint cooler than the canvas). The grid is never decoration in front of content — it lives only on the canvas and disappears under modules, so it reads as the table the work is laid out on.

On that table sit **modules**: flat dark-grey (`#1F1F1F`) blocks with 14pt corners, no shadow and no border, stacked vertically with 12pt gaps. Each module is one step of reasoning — a search, a question, a list of sources, an answer — and opens with a collapsible header: a small glyph (`✳`-style asterisk), a 16pt medium label, and a trailing chevron. Inside, content is ruled with 1pt hairlines, never boxed again.

Type is **light**. Headlines are SF Pro Light/Ultralight in white, large and airy; UI labels are Regular. Exactly **one word or phrase per screen** is set in an *italic New York serif*, tightly tracked so it reads condensed — it is the voice of the product ("specific", "this month", "Lisbon"). The contrast between featherweight sans and a single calligraphic serif word is the signature.

Colour is almost absent. Everything is graphite, grey and white — except **one teal pill** (`#22B8CF`) carrying the primary action, with dark teal-ink text (`#0B2A30`). It is always paired with an outlined ghost pill of equal size on its left. Data marks may borrow the teal, but no other hue ever appears.

**Key Characteristics:**
- Graphite canvas `#141414` with a 24pt, 0.5pt square grid in `#1E2122`, visible only between modules
- Stacked `#1F1F1F` modules, 14pt radius, 18pt inner padding, 12pt gaps — no shadows, no borders
- Collapsible module headers: asterisk glyph + 16pt medium label + trailing `chevron.up/down`
- Light-weight white SF Pro for headlines (300 / 200), Regular for UI
- One italic New York serif accent word per screen, tracked tight (−1.6pt at 44pt)
- Flat grey chips (`#2A2C2D`, 8pt radius); selected chip inverts to an outline in Ink
- Outlined text fields (1pt `#4A4A4A`, 6pt radius) — never filled
- One teal solid pill CTA + one outlined ghost pill, both 54pt tall capsules
- Hairline `#2B2B2B` rules between rows inside modules

## 2. Color Palette & Roles

### Accent
- **Teal** (`#22B8CF`): the primary CTA fill, the selected tab glyph, and data bars for the "deep" series. Max two teal elements per screen (CTA + one data series). Never text on graphite, never a background band.
- **Teal Ink** (`#0B2A30`): label colour on a teal pill. Semibold.
- **Teal Dim** (`#22B8CF` at 22% opacity): the secondary data series and progress track fills.

### Surfaces (Dark — primary mode)
- **Canvas** `#141414` — every screen, edge to edge, under status bar and home indicator.
- **Grid** `#1E2122` — 0.5pt lines every 24pt on the canvas only.
- **Module** `#1F1F1F` — the one container tone.
- **Chip** `#2A2C2D` — chips, segmented controls, small tag fills.
- **Hairline** `#2B2B2B` — rules inside modules and the nav-bar bottom rule.
- **Outline** `#4A4A4A` — text-field strokes, ghost-pill strokes, outlined tag chips.

### Text
- **Ink** `#F5F5F3` — headlines, titles, the accent serif, numerals.
- **Text** `#D9D9D6` — body, chip labels, row labels.
- **Secondary** `#9A9A97` — step lines, meta, units, placeholder text.
- **Tertiary** `#6A6A68` — section labels, counts, timestamps, axis ticks.

### Semantic
- **Answered**: outlined chip with a filled Ink 5pt dot. **Needs input**: outlined chip with a teal 5pt dot (counts as a data accent). No green, no red; errors are plain Ink sentences.

## 3. Typography & Hierarchy

- **SF Pro** for all UI (`.system(size:weight:)`), weights 200 / 300 / 400 / 500 only. No bold.
- **New York Italic** (`.system(size:, design: .serif).italic()`) — the accent word only, tracked −3.5% of size.
- **SF Mono** 12pt for source indices (`01`, `02`) and step numbers.

| Role | Size | Weight | Colour | Tracking |
|------|------|--------|--------|----------|
| Hero Headline | 40pt | 300 | Ink | −1.2 |
| Accent Serif | 44pt (in a 40pt line) / 34pt in titles | 400 italic | Ink | −1.6 |
| Thread Title | 30pt | 300 | Ink | −0.6 |
| Hero Numeral | 72pt | 200 | Ink | −2.5 |
| Nav Title | 18pt | 400 | Ink | 0 |
| Module Head | 16pt | 500 | Ink | 0 |
| Question | 16pt | 500 | Ink | 0 |
| Body | 15.5pt | 400 | Text | 0, line spacing +5 |
| Row Label | 15pt | 400 | Text | 0 |
| Chip | 14pt | 400 | Text | 0 |
| Meta | 13pt | 400 | Secondary | 0 |
| Section Label | 12pt | 500 | Tertiary | +0.4, sentence case |
| Mono Index | 12pt | 400 | Tertiary | 0 |

Principles: weight goes *down* as size goes up; hierarchy is size + whiteness, never boldness. Sentence case everywhere. Left-aligned inside modules; the cover headline may centre.

## 4. Component & Surface Craft

- **Module**: `RoundedRectangle(cornerRadius: 14, style: .continuous)` fill `#1F1F1F`, padding 18pt, full width minus 20pt margins. Header row 24pt tall: 15pt asterisk glyph (Ink) + 8pt + Module Head + Spacer + `chevron.up` 13pt Secondary. Collapsed modules show header + one Meta summary line.
- **Hairline**: 1pt `#2B2B2B`, inset to module padding.
- **Chip (filled)**: `#2A2C2D`, 8pt radius, 14pt label, 12pt × 9pt padding, 8pt gaps, wraps.
- **Chip (outlined tag)**: 1pt `#4A4A4A` stroke, transparent fill; counts in Tertiary after the label.
- **Chip (selected)**: fill clear, 1pt Ink stroke, label Ink, leading `checkmark` 11pt.
- **Text field**: 1pt `#4A4A4A` stroke, 6pt radius, 50pt tall, 16pt inset, placeholder Secondary. The cover prompt field grows to 132pt with a trailing toolbar row inside.
- **Primary pill**: Capsule, `#22B8CF`, 54pt tall, label 17pt 500 Teal Ink.
- **Ghost pill**: Capsule, 1pt `#4A4A4A` stroke, label 17pt 400 Ink. Always shares the row 50/50 with the primary pill, 12pt gap.
- **Nav bar**: 52pt tall, leading `xmark`/back glyph 18pt light, centred Nav Title with a small `chevron.down`, 1pt hairline below. No blur, no fill — it sits on the canvas.
- **Tab bar**: floating graphite capsule (`#1F1F1F`, 1pt `#2B2B2B` stroke), 4 light glyphs at 20pt, selected glyph teal with a 4pt teal dot beneath; 20pt from screen sides, above the home indicator.

## 5. Layout, Spacing & Rhythm

- Screen margin 20pt; module inner padding 18pt; module gap 12pt; section gap 28pt.
- Vertical rhythm snaps to the 24pt grid where possible: headline blocks start on a grid line; module tops are free.
- Rows inside modules are 48pt with hairlines between; step lines are 34pt (glyph 16pt + 12pt gap + Row Label).
- Cover: headline in the upper third, field + chips mid, suggestions lower, CTA row pinned above the home indicator.
- Scroll content gets 120pt bottom inset so the floating tab bar never covers a module.

## 6. Data, Media & Interactive States

- **Numerals**: 72pt Ultralight + 15pt Secondary unit on the baseline. Deltas as Meta ("+18% vs October").
- **Bar charts**: 10pt-wide bars, 3pt top radius, deep series teal, quick series Teal Dim, paired per week; 0.5pt dashed `#2B2B2B` gridlines; Mono labels.
- **Dot strip**: 7pt circles in a row; consulted = Text, cited = teal, skipped = Outline stroke.
- **Progress line**: 2pt tall, track `#2B2B2B`, fill Text (`#D9D9D6`); teal only when the thread needs input.
- **Steps**: done = `checkmark.circle` Ink; active = `circle.dotted` Secondary; question = `questionmark.circle` Secondary.
- **Selected**: outline-in-Ink, never a fill colour. **Pressed**: opacity 0.6. **Empty**: an asterisk glyph and one light 20pt sentence on the grid.
- **Media**: no photos. Day cards use abstract vector line drawings (horizon, sun circle) in Secondary on Chip fill.

## 7. Do's & Don'ts

**Do**
- Keep the grid faint enough that it is felt, not seen (≤ 8% luminance difference).
- Use exactly one italic serif word per screen.
- Pair every teal pill with a ghost pill.
- Let modules carry structure; rule inside them with hairlines.
- Keep weights light; let size and whiteness do the work.

**Don't**
- Don't add shadows, gradients, glass blur or borders on modules.
- Don't bold anything; no 600+ weights.
- Don't use teal for text on graphite or for more than two elements.
- Don't fill text fields; don't round them past 6pt.
- Don't use ALL-CAPS eyebrows or coloured section headers.
- Don't set more than one serif phrase, and never serif in body copy.
