# SVG rendering: `vector` and `svg`

Two Layer-0 modules: pure Sig, no allocator, no platform dependencies.

- `src/image/vector/`: a general 2-D path rasteriser.
- `src/image/svg/`: an SVG renderer on top of it, which writes into a
  caller's premultiplied BGRA8 buffer at any scale.

## `vector`

| piece | what it does |
| --- | --- |
| `Poly` | paths (lines, quadratic/cubic Béziers, SVG elliptical arcs, ellipses) flattened into caller-given point/contour slices. Curves are cut uniformly by the second-difference bound, so every chord stays within `tol`; `setTolerance(m, px)` sets it for the transform the path is drawn through. Arc vertices sit 2/3 of the sagitta outside the curve, so circles keep their area. |
| `Raster` | exact-area anti-aliased coverage, nonzero and even-odd. Edges add their signed area per cell; a running sum is the winding number. Coverage is accumulated one band at a time in a caller-given float buffer, so any size renders in fixed storage. |
| `stroke` | butt/round/square caps; miter/miter-clip/round/bevel joins with a miter limit; dashes with offset (restarting per subpath). Strokes are built in the path's own space (correct under non-uniform transforms) as positively wound pieces. Inner join corners are cut to where the offset edges cross, so the pieces tile without overlapping and anti-aliased edges stay exact. |
| `Painter`, `composite`, `Mask` | solid, linear and radial (focal point, focal radius) gradients with pad/reflect/repeat, and bilinear or nearest RGBA images. Opacity, A8 masks, luminance and alpha masks. Blend modes: source-over, destination-out, plus, and every separable mode of Compositing Level 1. Output is premultiplied BGRA8. |

Use: flatten into a `Poly`, `Raster.addPoly` (or `stroke`), then
`Raster.fill(rule, clip, band, &painter)`.

## `svg`

```zig
const svg = @import("svg");
var doc = try svg.Document.parse(text, storage);      // storage: svg.storageFor(text) bytes
const size = doc.size();                              // intrinsic size, CSS px
const stats = try doc.render(.{ .px = pixels, .width = w, .height = h, .stride = w * 4 },
    .{ .current_color = tint }, scratch);             // scratch: see svg.scratchFor(w, h, layers)
```

`svg.render(text, target, options, scratch)` does both steps in one call.
The document's viewport fills the target, or `Options.viewport`, which
clips. For a 2× image, make the target twice the size. `Stats` reports
geometry that did not fit (`truncated`) and effects that were skipped
for lack of scratch (`effects_skipped`); rendering never fails part-way.

Scratch holds about 2 MB of fixed parts (points, edges, coverage band;
the sizes are in `Options`). Each nesting of group opacity, mask or blend
mode adds one `w*h*4` layer, and each nesting of clip adds a `w*h` mask.

### Supported

- **Structure:** `svg` (nested viewports clip unless `overflow: visible`),
  `g`, `a`, `switch` (first child), `defs`, `use` (of elements, `symbol`
  and `svg`; `href` and `xlink:href`), `symbol`.
- **Shapes:** `path` (every command, implicit repeats, packed arc flags,
  error recovery), `rect` (rx/ry), `circle`, `ellipse`, `line`, `polyline`,
  `polygon`.
- **Coordinates:** the `transform` list, `viewBox`, `preserveAspectRatio`,
  and units (px, pt, pc, mm, cm, in, em, ex, %).
- **Styling:** presentation attributes, the `style` attribute, `<style>`
  sheets (`*`, type, `.class`, `#id`, `[attr]`, `[attr=v]`,
  `:first-child`, `:last-child`, descendant and child combinators),
  specificity, `!important`, `inherit`.
- **Paint:** `fill`/`stroke` (colour, `currentColor`, `url()` with
  fallback), the opacities, `fill-rule`, every `stroke-*` property,
  `vector-effect: non-scaling-stroke`, `paint-order`.
- **Colours:** the 148 named colours, hex (3/4/6/8 digits), `rgb[a]()`,
  `hsl[a]()`, and `color()` in srgb, srgb-linear and display-p3 (see
  `Options.p3`).
- **Gradients:** linear and radial, with `href` inheritance, units,
  `gradientTransform`, `spreadMethod`, and `fx`/`fy`/`fr`.
- **Patterns:** units, content units, `viewBox`, `patternTransform`, `href`.
- **Clipping and masking:** `clip-path` (`clipPathUnits`, `clip-rule`,
  `use` children, a `clip-path` on the `clipPath` itself), `mask`
  (luminance, or `mask-type: alpha`; `maskUnits`, `maskContentUnits`).
- **Compositing:** `opacity` (folded into the paint when an element has
  only one; a layer otherwise), `mix-blend-mode`.
- **Visibility:** `display`, `visibility`.
- **Images:** `image` with a base64 PNG `data:` URI, decoded by
  `png_decode`; honours `preserveAspectRatio` and `image-rendering`.
- **Template images:** `Options.template` draws every pixel in
  `current_color`, keeping its alpha.

### Apple asset-catalog SVGs

WhatsApp's catalogs hold 310 SVG renditions, 279 of them unique (Figma and
Illustrator exports plus compiled SF Symbols). They use paths, groups,
rects, circles, ellipses, `clipPath`, `mask` (userSpaceOnUse), one linear
gradient, one pattern holding an embedded PNG, `<style>` sheets,
`mix-blend-mode: multiply`, and `color(display-p3 …)`, mostly as a second
declaration after a hex fallback, sometimes alone. All 279 render.

**Compiled symbols.** These are glyph SVGs whose paths carry
`class="monochrome-N multicolor-N:colorName hierarchical-N:level"`, and
whose sheet carries `-sfsymbols-*` properties. The paths themselves say
`fill="none" stroke="black" stroke-width="0.085"`, a hairline preview.
When a document has these classes and `Options.symbols` is on (the
default), each layer is instead filled in the colour of
`Options.symbol_mode`:

- `monochrome`: `current_color`.
- `hierarchical`: `current_color` at `Options.hierarchy[level]` opacity
  (primary, secondary, tertiary, quaternary: 1, 0.5, 0.25, 0.18).
- `multicolor`: `tintColor` and `accentColor` → `tint_color` (or
  `current_color`), `labelColor` → `label_color`, and `system*Color` →
  Apple's light-mode system colours.

A layer whose class rule says `-sfsymbols-clear-behind: true` (with
`opacity: 0`) erases what the symbol drew beneath it: the gap around a
badge dot. Symbols render into a layer of their own, so the erasing never
reaches the caller's pixels.

Class selectors such as `.hierarchical-0:primary` are matched as literal
class names. A `:name` that is not a known pseudo-class is taken as part
of the class. `data-clipstroke-keyframes` (draw animation) is ignored.

**`color(display-p3 r g b)`** is converted to sRGB by default
(`Options.p3 = .convert`), which is what a colour-managed sRGB display
shows. Figma writes the same numbers as its hex fallback, so
`.as_srgb` reproduces the designer's sRGB values exactly. `.ignore`
treats `color()` as unsupported, so the hex declaration before it stands.

### Not rendered

Text, markers, filters, `foreignObject`, external references, scripting
and animation. Pattern tiles are not clipped to the tile rectangle. A
clip path applies its anti-aliased edge to each child separately, so
overlapping children inside a clip differ from a single clipped layer only
in edge pixels where they overlap.

## Verification

`sig test` covers both modules:

- `vector`: 19 tests (coverage against exact polygon areas, edge cells,
  fill rules, banding, clipping; stroke areas for caps, joins, miter
  limit, frames and dashes; gradients; blend modes).
- `svg`: 23 tests (number, transform, viewBox and path-data parsing;
  colours; XML; CSS; and rendered pixels for rects, circles, the cascade,
  group opacity, clips, masks, gradients, strokes, `use`/`symbol`,
  symbols, templates, patterns, PNG images, intrinsic size, plus every
  prefix of a feature-heavy document rendered without a crash).

From the repository root, `vector` runs on its own:

```powershell
sig test src/image/vector/vector.sig
```

`svg` needs its imports wired; run this one from a Unix-style shell such
as Git Bash:

```sh
sig test --dep vector --dep png_decode -Mroot=src/image/svg/svg.sig \
  -Mvector=src/image/vector/vector.sig --dep inflate -Mpng_decode=src/image/png_decode.sig \
  --dep sig_mem -Minflate=src/core/inflate.sig -Msig_mem=src/core/sig_mem.sig
```
