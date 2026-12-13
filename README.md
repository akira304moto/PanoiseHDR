# <img src="Resources/readme_icon.png" width="36" align="absmiddle" alt="PanoiseHDR"> PanoiseHDR

English | [中文](README_ZH.md)

A native **macOS 15+ panorama stitching and HDR compositing app** built with SwiftUI and Metal. It processes the entire pipeline in Display P3 floating point with full support for iPhone Adaptive HDR gain maps, and builds with Xcode Command Line Tools alone (zero third-party dependencies).

## Requirements & Build

* **Operating System**: macOS 15.0 or later
* **Build Tools**: Xcode Command Line Tools only (`xcode-select --install`); full Xcode is not required

```bash
./build.sh                 # Build for current architecture → build/PanoiseHDR.app
UNIVERSAL=1 ./build.sh     # Build Apple Silicon + Intel universal binary
open build/PanoiseHDR.app
```

> **Development Note**: Because Command Line Tools do not include SwiftUI macro plugins, the codebase avoids `@State` / `@Observable` macros and manages all UI state in `AppModel` (`ObservableObject`).

### App Icon

`Resources/AppIcon.icns` is drawn programmatically with CoreGraphics and packaged via `iconutil`. Regenerate it after any icon edits:

```bash
swift Tools/MakeIcon.swift Resources/AppIcon.icns
```

## Usage Guide

### 1. Import & Stitch

1. Drag photos or a folder of photos into the main window (or onto the Dock icon, or click **+** in the toolbar).
2. In the left sidebar, choose the projection (Auto / Planar / Cylindrical / Spherical), output resolution, processing options (Pre-Render Adjustment, Exposure Recovery, Deband), and **Performance → Power Saving** (off by default; runs stitching and export at background QoS primarily on Apple Silicon Efficiency Cores to reduce heat and power draw), then click **Stitch Panorama** or press `Return`. Exposure and color differences between frames are always matched automatically.
3. While stitching, the action button switches to **Stop Stitching**.

### 2. Pre-Render Adjustment (On by Default)

When **Geometry → Pre-Render Adjustment** is enabled, stitching pauses after feature registration and alignment so you can refine geometry directly on a fast low-resolution draft (simple feathering, without exposure compensation or seam optimization):

* **Rotation Slider**: Fine-tune horizon level.
* **Horizon Curve**: Press and drag vertically anywhere on the image to shape a smooth vertical-shift curve. Drag anchors horizontally to reposition them, or double-click an anchor to delete it.
* Clicking **Confirm & Render** (or pressing `Return`) folds the adjustment directly into the canvas-to-projection coordinate mapping (rotate around center, then apply per-column vertical shift). Optical flow, seam finding, and blending sample directly from the source photos onto the adjusted canvas, eliminating double-resampling blur and placing seams on the final geometry.

### 3. Preview, Zoom & Cropping

* **Zoom & Pan**: Fits to page width by default (also the minimum zoom). Pinch on a trackpad or press `⌘=` / `⌘-` to zoom up to 4×, `⌘0` to reset to fit width, and scroll to pan. Crop handles remain draggable while zoomed in, with deltas computed in canvas coordinates.
* **Adaptive Handle Sizing**: Crop handles inversely scale with zoom to maintain a consistent on-screen size. On very wide panoramas with a narrow crop box, handles automatically shrink along the short side and limit corner hit zones so they never obscure an entire edge.
* **Auto-Fit Mode (Default)**:
  * Automatically eliminates all transparent borders by maximizing $\text{width}^3 \times \text{height}$ for the largest inscribed opaque rectangle.
  * **Drag & Edge Locking**: Dragging an edge or corner constrains movement to the opaque region (clamping at the farthest feasible boundary) while recalculating optimal positions for unlocked edges in real time. Dragged edges automatically **lock** so subsequent edge drags or rotations leave them fixed (if a rotation makes a locked edge infeasible, it unlocks and falls back to full auto-fit).
  * **Double-Click to Expand**: Double-clicking an edge or corner pushes it out to the opaque boundary and **unlocks** it while keeping all other edges in place.
  * Switching crop modes, re-stitching, or applying a horizon curve clears all edge locks.
* **Manual Mode**: Freely drag any edge, corner, or the entire crop rectangle without opaque-region constraints.

### 4. Post-Render Rotation & Horizon Curve

* **Rotation** (button next to the crop mode toggle): Opens a precision bottom dial (`-3°` to `+3°`, `6°` span, `~0.014°/pt`, snaps near `0°`, with a **Reset** button) and overlays a horizontal/vertical alignment grid while dragging. The canvas rotates around its center and expands to the rotated bounding box so nothing is clipped; the crop box updates live according to the active crop mode.
* **Horizon Adjustment** (**Horizon** button in the preview bottom bar): Overlays a sparse reference grid on the low-res preview (temporarily hiding the crop box to prevent accidental drags). Drag vertically to build a **shape-preserving cubic interpolation** curve across the canvas width (endpoints default to 0, and anchors can be dragged all the way to the left/right edges without overshoot). Maximum shift is 4% of canvas height, drag sensitivity is 1/4 of screen displacement, and each column shifts purely vertically so vertical structures stay straight. Releasing a drag, double-clicking an anchor, or clearing the curve updates the full preview, crop, and export in real time, combined with rotation into a single resampling pass.

### 5. Export

* Press `⌘E` or `Return` to export (the button changes to **Stop Export** while saving). HDR previews are shown on EDR-capable displays; SDR displays preview the SDR base image.
* **Default Save Location**: The save panel defaults to the folder containing the first source photo and suggests `<first_photo_name>_pano.<ext>` (or `<first_photo_name>_全景.<ext>` in Chinese).
* **Atomic Safe Write**: Encoding runs entirely in a system temporary directory (preventing ImageIO dot-prefixed temp files from triggering iCloud Drive hidden-flag glitches), then atomically moves the completed file into place so cancelling never leaves partial files or overwrites existing ones.
* **Non-Destructive Re-Export**: Changing format (HEIC / JPEG), bit depth (Auto / 8-bit / 10-bit), or quality only affects export—no re-stitching required.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `Return` | Start stitching / Confirm pre-render adjustment / Export panorama (context-aware) |
| `Esc` | Stop stitching / Stop export / Clear photo list when idle |
| `⌘ E` | Export panorama |
| `⌘ =` / `⌘ -` / `⌘ 0` | Zoom in / Zoom out / Fit to width |
| `⌘ Z` / `⇧ ⌘ Z` | Undo / Redo crop and geometry edits |

## Pipeline & Algorithms

```
Decode → Feature Registration & Bundle Adjustment → Leveling & Projection → Local Parallax Alignment → Exposure & HDR Unification → Dynamic-Programming Seams → Metal Multi-Band Blending (+ Optional Deband) → Crop Solver & Export
```

### 1. Decode (`ImageIO.swift`)

* Decodes photos via CoreImage with EXIF orientation applied; both the SDR base image and HDR (`expandToHDR` gain map expansion) are rendered into **Display P3 floating point**.
* Simultaneously generates a **full-resolution grayscale image** (for subpixel refinement) and a **~1/4-resolution image** (for feature extraction, exposure solving, and optical flow).

### 2. Registration & Bundle Adjustment (`Features.swift` / `Registration.swift`)

* **Feature Matching**: Extracts corners and descriptors on a cylindrical pre-projection → RANSAC pure-rotation model → guided re-matching around the candidate rotation with probabilistic verification to reject false matches.
* **Initial Spanning Tree**: Builds a maximum spanning tree weighted by inlier count to chain initial camera rotations into a shared coordinate frame.
* **Parallax-Aware Bundle Adjustment**: Jointly optimizes camera rotations, focal lengths, and per-correspondence inverse depth with a **Huber robust kernel**:
  * Handheld rotation introduces near-field parallax when the lens is offset from the pivot axis. Modeling inverse depth absorbs foreground parallax so camera rotations lock onto distant structure instead of tilting horizons.
  * A `0.02` ridge regularization on inverse depth prevents depth/rotation gauge drift without suppressing parallax absorption.
* **Full-Resolution Subpixel Refinement**: Uses the global model to predict perspective warp, runs **Lucas–Kanade subpixel refinement** on features and an overlap grid at full resolution, and performs two additional bundle-adjustment passes.

### 3. Leveling & Projection (`Registration.swift` / `PreRender.swift`)

* **Camera Wave Correction**: Fits the panning axis (plane normal of camera x/z axis circles), invariant to overall pitch and roll.
* **Vertical-Line Leveling**: Extracts straight edges (building corners, pillars) across frames. Each edge and optical center defines a plane that must contain the true vertical direction; robust solving corrects residual tilt (automatically skipped if too few vertical lines are found).
* **Automatic Projection**: Uses **Planar** when horizontal FOV ≤ 30° (straight lines, minimal edge stretch), **Cylindrical** for wider horizontal pans, and **Spherical** when vertical FOV is also wide.

### 4. Local Parallax Alignment (`Flow.swift`)

Handles residual handheld foreground/background parallax that a single rotation cannot resolve:

* **Dense Overlap Optical Flow**: Pyramid Lucas–Kanade dense flow across each overlapping image pair.
* **Geometric & Directional Constraints**:
  * **Horizontal-only displacement**: Handheld parallax is predominantly lateral; filtering diagonal/vertical components prevents moving waves from bending horizons.
  * **Windowed large-scale vertical smoothing**: Vertical smoothing (`σ = 300`, max window radius `500` rows) prevents abrupt foreground/background jumps from curving vertical facades into S-shapes while avoiding distant towers mixing with foreground below.
  * **Confidence & Extrapolation**: Combines forward-backward consistency, texture strength, and post-warp agreement into per-pixel weights smoothed via two-scale normalized convolution.
  * **Three-Way Overlaps & Determinism**: Only the two highest-weight frames align in triple overlaps (preventing internal seams); pairs fully covered by a third frame are skipped; pairwise fields are solved independently and accumulated in deterministic order for **bit-identical** results.
* **Pairwise Verification & Symmetric Split**: Adopted only when textured-region error drops by **> 15%**; displacement is split 50/50 between the two frames and smoothly tapers to 0 at overlap boundaries.
* **Seam-Band Fine Flow**: Validates each `13×13` window along seam corridors for structure and error reduction before applying light vertical smoothing (`σ = 60`, radius `180`) on horizontal shifts while leaving vertical shifts unsmoothed for crisp railing/wire alignment.

### 5. Exposure Matching, Exposure Recovery & HDR Unification (`Exposure.swift`)

* **Per-Channel Sparse Grid**: Fits a `16×12` smooth RGB gain field per frame in log space via IRLS + direct sparse CSR Jacobi-preconditioned conjugate gradient, automatically down-weighting parallax/content mismatches to avoid halos around trees.
* **Two Exposure Modes (Sidebar "Exposure Recovery" Toggle)**:
  * **Off (Default)**: Unifies overlap exposure, relaxes large-scale gains back by 80% (`relaxExposure`) while keeping overlaps seamless, and anchors highlights (`anchorHighlights`, gain ≤ 1) to preserve the original scene's macro tonal gradient.
  * **On (Exposure Recovery)**: Skips large-scale relaxation to undo smartphone auto-exposure brightening on dark sides, paired with:
    * **EXIF Exposure Trend (`exifTrend`)**: When EXIF exposure spread exceeds 1 EV (full strength ≥ 1.8 EV) in non-bright-daylight scenes (max BV < 10.5), smooths EXIF vs. solved gain residuals (`σ = canvas long edge / 16`) and restores up to `0.5` EV of macro tonal gradient.
    * **EXIF-Scaled Darkening**: Highlight anchoring scales by `clamp((ΔEV - 0.1) / 0.4, 0, 1)` so AE-locked sets stay at original brightness.
    * **Highlight Gauge (`gaugeToHighlights`)**: Anchors the 98th percentile of bright-pixel (luma ≥ 0.45) log gains to 0 so skies never blow out.
    * **Adaptive Soft Shoulder (`rangeShoulder`)**: $C^1$-continuous monotonic compression $f(m) = \text{knee} + \frac{m - \text{knee}}{1 + a(m - \text{knee})}$ scaled uniformly across RGB to preserve hue, recording compressed headroom back into the HDR ratio.
    * **Highlight Preservation & Light/Surface Separation**: Uses max-channel brightness, dual morphological openings, 8-connected diffusion, and iPhone gain-map headroom curves to separate emissive lights from lit surfaces. Exposes **Light Brightness (default 80%)** and **Surface Brightness (default 75%)** sliders (40%–100%, step 5%) plus **peak boost** for bright LEDs.
* **HDR Headroom Unification**: Applies the same smooth-field solver to unify per-frame HDR/SDR ratios across overlaps.

### 6. Seam Optimization & Feathering (`Seams.swift`)

* Initializes pixel ownership by distance to valid image borders, then searches minimum-cost seams inside overlap corridors via **dynamic programming** (allowing multi-pixel horizontal steps to route around treetops and combining fine detail with `16 / 64` px regional differences to avoid moving waves or pedestrians).
* Applies two-pass box-blur feathering (~`10 px` radius scaled with output, ~`20 px` transition) to seam masks before blending to prevent hard cuts across fine water ripples.

### 7. GPU Multi-Band Blending & Debanding (`Render.swift` / `GPU.swift` / `GPUExtra.swift` / `Deband.swift`)

* **Metal GPU Acceleration**: Per-pixel inverse projection, parallax shift, bicubic resampling, exposure gains, seam lookup, **up to 11-level Laplacian pyramid blending & reconstruction**, pyramid Lucas–Kanade dense optical flow, vertical Gaussian blur, hole filling, seam mask feathering, per-tile HDR/SDR ratio computation, and final result packing run in Metal compute shaders using zero-copy shared CPU/GPU memory. Falls back to an identical CPU path if no GPU is available.
* **Optional Flat-Area Debanding (`Deband.swift`, off by default)**: Classifies flat sky (`≤ 0.3` levels) vs. textured areas (`≥ 0.45` levels) in `4×4` blocks, applies 3-pass normalized box blur exclusively on flat blocks (equivalent `σ ≈ 48 px`), and replaces only eroded flat neighborhoods within `≤ 2` levels of the local mean. When Bit Depth is set to Auto with Deband enabled, HEIC automatically exports in **10-bit**.

### 8. Crop Solver & HDR Export (`CropSolver.swift` / `ImageIO.swift` / `Result.swift`)

#### Opaque Crop Solver & Rotation Mapping

* Discretizes the canvas onto a grid (up to `2400` cells on the long edge unrotated; `900` cells when rotated for real-time handle responsiveness) and solves the optimal opaque rectangle ($\text{width}^3 \times \text{height}$) via a **histogram stack algorithm** supporting free, single-edge, corner, and opposite-edge locks, followed by pixel-exact trimming for zero transparent pixels.
* Rotated output maps back via $p = R(-\theta)(p' - c_1) + c_0$ requiring all four bilinear neighbors to be valid; `0°` output is bit-identical to unrotated export.

#### Custom Adaptive HDR Gain Map & Encoding

* **Custom Gain Map (`makeISOGainMap`)**: Computes the gain map directly from the stitching `hdrOffset = 1/64` and blended HDR/SDR ratio, calibrated to the `0.01%–99.99%` range with triangular dithering before quantization and `AlternateHeadroom` set to $\log_2$ of the 99.99th percentile HDR peak—avoiding dark-end banding caused by CoreImage's default `1e-5` offset.
* **HEIC**: Outputs an SDR primary image (tiled at ≤ `2048 px` via ImageIO to stay within HEVC frame limits) + half-resolution Adaptive HDR gain map. Auto bit depth inspects sources (8-bit if all sources are 8-bit; 10-bit for higher bit depth, unknown sources, or when Deband is enabled).
* **JPEG**: Independent 8-bit dithered primary and gain-map streams (no transparency).
* **Metadata**: Inherits EXIF / GPS / TIFF / IPTC metadata from the frame closest to the panorama center, updates dimensions/orientation, and sets `CompositeImage = 2`.

#### Quality & File Size Reference

The quality slider is calibrated to JPEG (default 80%). HEIC maps to perceptually equivalent MS-SSIM quality via `OutputFormat.encoderQuality` (sizes include HDR gain maps; HEIC is typically 20%–35% smaller than JPEG at equal visual quality):

| Slider (JPEG Quality) | 30% | 50% | 60% | 70% | 80% | 90% | 95% |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **HEIC Encoder Quality** | 0.18 | 0.39 | 0.45 | 0.51 | 0.54 | 0.56 | 0.57 |
| **HEIC / JPEG Size Ratio** | 76% | 80% | 79% | 74% | 72% | 65% | 67% |

## Memory Control & Debug Variables

* **Streaming Decode & Low Peak Memory**: Source frames are decoded in tiles (`renderTiles`) to build full-resolution grayscale and downsampled RGB without allocating full-frame planar buffers. `StitchResult` stores a single half-float `log2` HDR/SDR ratio channel instead of 3 linear HDR planes (reconstructing HDR on demand for preview and gain-map export). Intermediate seam/flow/coverage buffers are released as soon as consumed, per-plane memory is reclaimed via `madvise(MADV_FREE)`, and CoreImage/Metal dispatches are wrapped in `autoreleasepool`.
* **Immediate Large-Buffer Reclamation**: `Info.plist` sets `MallocLargeCache=0` via `LSEnvironment` so multi-GB image planes and pyramids are returned to macOS immediately after stitching (`build.sh` runs `lsregister -f` to refresh Launch Services).
* **Force CPU Path**: Launch with `PANO_NOGPU=1` to bypass Metal GPU and verify bit-level agreement with the CPU path. `PANO_NOFLOW=1` skips local parallax optical flow while preserving pre-render rotation and horizon geometry.

## Shooting Tips

* Rotate around the lens optical center horizontally and minimize side-stepping.
* Keep **30%–50%** overlap between adjacent frames.
* Lock exposure and focus (**AE/AF Lock**) before panning for the smoothest tonal transitions.

## Tuning & Validation Log

See [TUNING.md](TUNING.md) (Chinese).

## Project Structure

```
PanoiseHDR/
├── build.sh                  # Build (supports UNIVERSAL=1), sign & lsregister script
├── Info.plist                # App config (macOS 15.0+, en/zh-Hans, MallocLargeCache=0)
├── README.md                 # English documentation
├── README_ZH.md              # Chinese documentation
├── TUNING.md                 # Test-case tuning & validation log
├── Resources/
│   ├── AppIcon.icns          # App icon
│   └── AppIcon.png           # Icon preview
├── Sources/
│   ├── L10n.swift            # Localization helper
│   ├── App.swift             # App entry, AppModel state, shortcuts & export flow
│   ├── MainView.swift        # Main window, photo list & parameter sidebar
│   ├── PreviewView.swift     # Panorama preview, zoom/pan, crop box, rotation & horizon tools
│   ├── PreRenderView.swift   # Pre-render geometry adjustment UI
│   ├── PreRender.swift       # Low-resolution pre-render draft generator
│   ├── ImageIO.swift         # SDR/HDR decode, makeISOGainMap & HEIC/JPEG encoding
│   ├── Features.swift        # Cylindrical pre-projection corners & descriptors
│   ├── Registration.swift    # RANSAC matching, MST init, bundle adjustment & LK refinement
│   ├── Flow.swift            # Dense overlap optical flow, seam refinement & verification
│   ├── Exposure.swift        # Sparse-grid exposure matching, recovery, EXIF trend & highlights
│   ├── Seams.swift           # Dynamic-programming seam optimization & mask feathering
│   ├── Render.swift          # Multi-band Laplacian pyramid blending & CPU path
│   ├── GPU.swift             # Metal compute shaders (resampling, exposure & pyramid blend)
│   ├── GPUExtra.swift        # Extended Metal shaders (optical flow, hole fill, feather, reconstruct & pack)
│   ├── Deband.swift          # Flat-area debanding algorithm
│   ├── CropSolver.swift      # Histogram-stack optimal crop solver, locks & rotation mapping
│   ├── Stitcher.swift        # End-to-end stitching pipeline & options
│   ├── Result.swift          # In-memory canvas result & cropped export generator
│   └── Math.swift            # Vector, matrix & projection math utilities
└── Tools/
    ├── MakeIcon.swift        # CoreGraphics generator for AppIcon.icns
    ├── VerifyPreview.swift   # Preview vs. render consistency checker
    └── verify-preview.sh     # Verification script
```

## License

This project is licensed under the [GNU General Public License v3.0](LICENSE).

## Support

If you find this project helpful, feel free to support development on [Buy Me a Coffee](https://buymeacoffee.com/akira304moto).
