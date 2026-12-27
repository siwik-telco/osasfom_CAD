# osasfom_cad

A macOS application for designing antennas and running FDTD electromagnetic
simulations on them — geometry modelling, meshing, solving and post-processing
in one place.

Geometry is **parametric**. Every dimension, position and rotation is an
expression, not a number, so a patch width can be
`lambda0 / 2 * sqrt(2 / (eps_r + 1))` and follow its variables. The project
file stores the source text; the numbers are derived on every edit.

```
f0_GHz   = 2.42
lambda0  = c0 / (f0_GHz * 1e9) * 1000
patch_w  = lambda0 / 2 * sqrt(2 / (eps_r + 1))
patch_l  = lambda0 / 2 / sqrt(eps_eff) - 2 * d_l
```

Change `f0_GHz` and the antenna re-dimensions itself.

![Patch antenna model in the main interface](Images/Interface.png)

<sub>Main window: model tree, parametric viewport, inspector.</sub>

---

## Contents

- [Installing](#installing)
- [Building from source](#building-from-source)
- [A first model in five minutes](#a-first-model-in-five-minutes)
- [Features](#features)
  - [Parametric expressions](#parametric-expressions)
  - [Geometry](#geometry)
  - [Transforms and arrays](#transforms-and-arrays)
  - [STL import and export](#stl-import-and-export)
  - [Materials](#materials)
  - [Simulation setup](#simulation-setup)
  - [Ports](#ports)
  - [Meshing](#meshing)
  - [Running a solve](#running-a-solve)
  - [Results](#results)
  - [Surface fields](#surface-fields)
  - [Viewport](#viewport)
  - [Files and interchange](#files-and-interchange)
- [Architecture](#architecture)
- [Accuracy: what to trust](#accuracy-what-to-trust)
- [Testing](#testing)
- [Licence and credits](#licence-and-credits)

---

## Installing

**Requirements:** macOS 13 (Ventura) or later. Intel or Apple Silicon — the
shipped build is universal and runs natively on M-series.

Nothing else needs installing. The Swift runtime has been part of macOS since
10.14.4, and AppKit, SwiftUI, SceneKit and Charts are all system frameworks.

Take `osasfom_cad-<version>.dmg` from `dist/`, open it, drag the app to
Applications.

### Gatekeeper

The build is signed **ad-hoc**, not with an Apple Developer ID. On the machine
that built it that is fine. On any other Mac, Gatekeeper will refuse to open it
on the first attempt. Either:

- right-click the app → **Open** → **Open** again, or
- clear the quarantine flag:

```bash
xattr -dr com.apple.quarantine /Applications/osasfom_cad.app
```

Distributing without that step requires a Developer ID certificate and
notarisation (`xcrun notarytool`).

---

## Building from source

```bash
git clone <repository> && cd osasfom_cad
swift build -c release          # library + executable
swift test                      # full test suite
swift run -c release osasfom_cad
```

To produce a distributable `.app`, `.pkg` and `.dmg`:

```bash
./Scripts/build-app.sh                    # universal (arm64 + x86_64), the default
./Scripts/build-app.sh --arm64            # Apple Silicon only
./Scripts/build-app.sh --x86_64           # Intel only
VERSION=1.2.0 ./Scripts/build-app.sh      # stamp a version
```

> `--native` means the *build machine's* architecture, not the target. Run on
> an Intel Mac it produces an Intel-only binary that an M-series Mac will run
> under Rosetta. For native Apple Silicon use the default or `--arm64`.

Verify what you got:

```bash
lipo -archs dist/osasfom_cad.app/Contents/MacOS/osasfom_cad
```

Note that `swift test` runs in debug by default, which makes the end-to-end
FDTD tests punishingly slow. Use `swift test -c release` — the full suite drops
from tens of minutes to about two.

---

## A first model in five minutes

1. **New project.** Set the length unit (mm by default) in the Body inspector.
2. **Variables.** Open the variables panel and add `f0_GHz = 2.42`, then
   `lambda0 = c0 / (f0_GHz * 1e9) * 1000`. `c0`, `pi`, `eps0`, `mu0` and `z0`
   are built in.
3. **Geometry.** Model ▸ **+** ▸ Box / Cylinder / Sheet. Type expressions into
   the dimension fields, not numbers.
4. **Material.** Materials tab — assign PEC to the metal, a dielectric to the
   substrate.
5. **Port.** Simulation tab ▸ Ports ▸ Add lumped port. Type the terminal
   coordinates, or use the pick button and click a body face in the viewport.
6. **Frequency and domain.** Simulation tab — set the sweep range; leave the
   domain on Automatic.
7. **Mesh.** Tick **Mesh** in the viewport legend to see the grid the solver
   will use, and the real cell count.
8. **Run.** Run tab ▸ Run. Watch the progress and the live energy-decay figure.
9. **Results.** S11 chart and table, far-field pattern if enabled, and the run
   is kept in the history so the next one can be compared against it.

Or start from a finished one: [`models/`](models/README.md) has two patches, an
LTE log-periodic array and a horn, ready to run.

---

## Features

### Parametric expressions

Every numeric field in the app accepts an expression.

**Constants:** `pi`, `tau`, `e`, `c0` (m/s), `eps0`, `mu0`, `z0`.

**Functions:** `abs`, `sqrt`, `cbrt`, `exp`, `log`, `ln`, `log10`, `log2`,
`sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `sinh`, `cosh`, `tanh`,
`sind`, `cosd`, `tand` (degree variants), `floor`, `ceil`, `round`, `sign`,
`deg`, `rad`, `atan2`, `pow`, `hypot`, `mod`, `min`, `max`, `clamp`, `lerp`.

Variables may reference other variables. Circular references, unknown names
and syntax errors are reported as diagnostics against the field that caused
them rather than failing the whole model.

### Geometry

**Primitives**

| Primitive | Defined by |
|---|---|
| Box | absolute begin/end on each axis |
| Cylinder | radius, begin/end along a chosen axis |
| Sheet | width, depth, and begin/end along its normal — **zero thickness is legal** |
| Mesh | an imported STL triangle soup |

A zero-thickness sheet is the right way to model PCB metal: it costs no cells,
and the solver imposes it as a perfect-conductor boundary condition on the grid
edges lying in its plane rather than trying to average a surface over cell
volumes. That holds for PEC and for any material that conducts like one across
the band — Copper and Aluminium do, with σ/ωε far above 10⁵. A zero-thickness
sheet of anything else has no volume to fill, so it is left out of the
simulation and the run says so.

**Booleans.** Each body carries an ordered history of Add (union), Subtract
(difference) and Trim (intersection) steps, each with its own primitive and
placement. The history is editable after the fact — steps can be disabled,
reordered or removed. Booleans are evaluated analytically for the physics and
by BSP CSG for display, so the viewport and the solver cannot disagree. The
one exception is a zero-thickness sheet, which has no volume for CSG to cut:
the viewport draws it whole, while the solver still cuts slots and holes out
of it and joins added pieces, edge by edge.

**Placement.** Position, rotation (Euler, XYZ) and scale, all parametric.
Negative scale mirrors, and triangle winding is corrected so lighting stays
right.

**Priority.** Where bodies overlap, the higher priority wins; ties break by
list order. This is what lets a trace sit on top of a substrate.

### Transforms and arrays

Right-click a body (or a multi-selection) → **Transform…**

- **Translate** by an X/Y/Z offset
- **Rotate** about X, Y or Z, by an angle, through a centre point
- **Mirror** through a plane normal to X, Y or Z
- **Copy**, with a repetition count — copy *k* gets the transform applied *k*
  times, so a 20 mm offset with three copies lands them at 20, 40 and 60 mm

Translation composes **symbolically**: `s_dip` becomes `s_dip + 3 * (spacing)`,
so an array built on a variable still follows it. Rotation and mirroring need
the body's current orientation as a matrix and therefore resolve to literals;
the dialog warns before it flattens a parametric placement.

A mirror is capped at one copy — mirroring twice returns a body to where it
started. The whole operation, however many bodies and copies, is one undo step.

### STL import and export

**File ▸ Import STL… (⌘I).** Both ASCII and binary are read. The flavour is
decided by arithmetic (a binary file is exactly `80 + 4 + 50·count` bytes), not
by looking for the word `solid`, which plenty of binary writers put in their
header.

STL carries no units, so the open panel asks which unit the file is in and
converts into the project's. The mesh is recentred on its bounding box and the
offset becomes the body's position, so it lands where the file put it while
still obeying the centred-on-origin convention every primitive uses.

An imported mesh is a **first-class body**: it meshes, voxelises, takes part in
booleans and simulates. Point-in-solid uses a BVH-accelerated ray-parity test
(~600 ns at 49 k triangles), because the FDTD material provider samples
containment tens of millions of times while building the operator. Meshes are
checked for watertightness; an open one falls back to a majority-of-three-rays
vote and the inspector says so.

**File ▸ Export STL… (⇧⌘E)** writes all visible geometry as binary STL in the
project's unit.

### Materials

Built-in library: **Vacuum**, **PEC**, **Copper**, **Aluminum**, **FR-4**,
**Rogers RO4003C**, **PTFE**. Custom materials can be added with:

- relative permittivity and permeability
- electric and magnetic conductivity
- a kind: dielectric/conductor, perfect electric conductor, perfect magnetic
  conductor
- dispersion: none, Debye (multi-pole), Drude, or Lorentz (multi-pole)
- a display colour with transparency

Only materials actually assigned to a visible body influence the mesh, so an
unused high-permittivity entry in the library does not silently shrink every
cell in the model.

### Simulation setup

**Domain** — Automatic (model bounds plus padding), From frequency (padding
derived from the wavelength), or Manual bounds. Padding is itself parametric,
so `lambda0/2` works.

The absorbing layer is cut from that padding — it is the outermost PML cells
of the domain — so its thickness follows the mesh. A run is refused if the
layer reaches into a body, and warns when the model comes closer to it than
λ/8 at the lowest frequency. A body that runs all the way through the layer to
the edge of the domain, such as a substrate or ground plane meant to look
infinite, is exempt on that face.

**Boundaries** — per face: PML (convolutional, CFS), Electric wall (PEC),
Magnetic wall (PMC), Periodic. PML cell count is configurable. Walls sit
exactly on the domain's outermost grid line, and an absorbing layer is backed
by an electric wall. A magnetic wall is an exact symmetry plane: half a model
closed by one rings at the same frequency as the whole.

> **Periodic is not implemented.** Selecting it simulates the face as an
> electric wall, and the model reports a warning. Use Electric/Magnetic walls
> for symmetry-plane and broadside unit-cell work.

**Frequency** — minimum and maximum of the swept band.

**Excitation** — Gaussian pulse (broadband, the usual choice), sinusoidal
(steady state), or step with a smooth rise.

**Solver** — energy-decay end criterion in dB, maximum time steps, Courant
factor.

**Monitors** — named regions or planes for E-field, H-field, current density,
power flow or far field at chosen frequencies.

> **Monitors are not yet recorded.** They can be defined, saved and exported in
> the solver deck, but the FDTD run ignores them — nothing is captured and no
> field data comes back. Far-field patterns come from the separate
> near-to-far-field surface, which *is* implemented, and are unaffected.

### Ports

**Lumped port.** A two-terminal element across a gap: a series resistance at
the reference impedance plus a soft voltage source. Terminals are given as
coordinates, or picked by clicking a body face in the viewport. The port spans
**every** Yee edge between its terminals, sharing the reference impedance and
the source voltage between them by edge length, so a gap wider than one cell is
modelled as the series chain it is.

**Waveguide port.** A TE*m*₀ mode imposed over a rectangular cross-section. The
broad wall is taken from the rectangle, so a port drawn either way up still
excites the fundamental. Cutoff and the dispersive modal wave impedance
`η/√(1−(f_c/f)²)` follow from the geometry and the medium filling it, both
sampled rather than assumed. The inspector shows the live cutoff frequency and
warns when the swept band sits below it; a run whose whole band is below cutoff
is refused with the number.

Turning a guide in space does not change its return loss: the sign of the modal
H follows from how the cross-section sits relative to the direction of travel.

The region's depth along the propagation axis is the **de-embedding distance**:
the source sits on the launch face and the probe on the far one, because
measuring where you inject cannot separate the source's own backward wave from
a reflection.

Ports may be excited or passive; passive ports are still recorded.

### Meshing

A non-uniform Yee grid built from:

- **Cells per wavelength** at the highest frequency in the densest material.
  No cell is wider: a span is split into whole cells at or below the target,
  never rounded up to wider ones
- **Max / min cell size** overrides
- **Snap to body faces** — grid lines pinned to every body and boolean-tool
  face, so a cut lands where the numbers say
- **Thirds rule** on the in-plane edges of metal sheets — a line a third of a
  cell inside the metal and one two thirds outside, rather than one on the
  edge, where the singular edge field makes metal act about a third of a cell
  wider than drawn. An edge falls back to a line on itself where another line
  would crowd its cell, such as a substrate ending where its ground does
- **Minimum cells per feature** — at least 4 across a dielectric layer, 3
  across a metal sheet or a strip or slot in one, and 2 across a lumped port's
  gap, each configurable. A feature thinner than a tenth of its cell is left
  alone, since resolving it would only shrink the time step
- **Thin metal as a surface** — metal thinner than a tenth of its cell, such
  as 35 µm copper drawn as a box, is meshed on a single plane instead of
  forcing cells as thin as the copper
- **Fixed lines** per axis
- **Refinement regions** with their own target cell size
- **Max growth ratio** — cell size ramps geometrically between regions instead
  of stepping, which is what the Yee coefficients are least forgiving of

Grid lines are pinned at port terminals automatically.

### Running a solve

The Run tab starts and stops a simulation and shows live progress, grid size
and the residual energy in dB.

A run ends on whichever comes first:

- **Energy decay** — stored field energy falls the requested number of dB
  below its peak. This is the convergence criterion: the S-parameter DFT
  assumes the fields have rung down, and a truncated time series produces
  spectral leakage. The energy is the grid's ½CV² + ½LI², and the test takes
  its largest value over the last period of the lowest frequency, so a
  momentary dip cannot end the run early.
- **Maximum time steps** — reported as *not* converged, with the shortfall
  spelled out, because a spectrum from a still-ringing structure looks
  plausible and is not.
- **Stop**, which still yields a (less converged) spectrum from what was
  recorded.

The criterion waits out the excitation before it can fire, and stands down
entirely for a source that never stops driving (sinusoidal, step), where energy
plateaus instead of decaying.

The volume update is multithreaded across CPU cores.

### Results

**Return loss** — S11 magnitude in dB and phase across the swept band, as a
chart or a table. The plotted sub-range can be narrowed after the fact without
re-simulating, since the DFT can be evaluated at any frequency from the
recorded time series (clamped to the band actually excited).

**Far field** — 3D radiation pattern overlaid on the model, plus principal-plane
cuts. Quantities: directivity, realized gain (folding in loss and mismatch), or
normalized. Derived figures include beamwidth, front-to-back ratio and
efficiency. All four tangential fields are interpolated to the same point of the
recording surface, so a symmetric antenna gives a symmetric pattern. Efficiency
is radiated over accepted power as computed, not capped
at 100%: for a lossless antenna it is the run's own accuracy check, and a value
more than 5% over is flagged.

**Surface fields** — E, H and surface current painted on the model's own
metal, at frequencies chosen before the run. Linear or dB, with a scaling
model described below.

**Run history** — every run is stored with a snapshot of the variable values it
used, which is what makes two runs comparable. The comparison view labels runs
by whichever variables differ between them and reports the shift in the deepest
dip.

**Export** — **File ▸ Export Return Loss… (⇧⌘R)** writes CSV or Touchstone
(`.s1p`, read by every VNA and simulator).

### Surface fields

Electric field, magnetic field and surface current, painted on the model's own
metal.

Switch it on under **Simulation ▸ Surface Fields** and list the frequencies you
want. Like the far field, and for the same reason, the frequencies must be
chosen **before** the run: the fields are accumulated as a running DFT while
the solver steps, and a frequency that was not named cannot be recovered from a
finished run. Unlike S11 — one time series at one point, re-evaluable at any
frequency afterwards — a time series for every surface cell is cells × timesteps
and is not storable.

**What gets found.** The surface is read off the grid, not off the CAD bodies.
After `calcECOperator()` every edge the solver treats as metal has had its
update coefficients zeroed — whether it got there by volume averaging, by being
too lossy to step, or by being an edge of an infinitely thin sheet — so reading
metal back off those coefficients finds exactly what the simulation contains.
That includes the zero-thickness patches a geometric test would miss entirely,
and it cannot drift from the physics the way a second geometry traversal would.
A face is recorded when its four in-plane edges are all metal and at least one
of the two cells it separates is not solid metal, which keeps the interior
faces of a thick conductor — where there is nothing to see — out of the map.

The consequence worth knowing: this finds **conductors only**. A dielectric
has no metal edges, so a substrate's surface is not mapped and a model with no
metal the mesh resolves has no surface at all — which the run says rather than
showing an empty map.

**The three quantities.**

| Quantity | What it is | Unit |
| --- | --- | --- |
| E-field | the two in-plane components plus the normal component from whichever side of the face is not inside metal | V/m |
| H-field | the normal component at the face centre plus the tangential pair from the stronger side | A/m |
| Surface current | \|J_s\| = \|n̂ × (H_above − H_below)\| — the boundary condition itself | A/m |

Recording the *jump* in tangential H rather than one side is what makes one
expression cover both cases: inside a thick conductor H is zero and the jump
reduces to n̂ × H_outside, while a zero-thickness sheet has field on both sides
and both contribute.

On an antenna the three are complementary, and reading only one is how a design
gets misjudged. A half-wave dipole's current peaks at the feed and falls to a
null at each tip; its E peaks at the tips, a quarter wavelength away, where the
charge piles up. A patch works the same way — current maximum through the
centre, field maximum at the radiating edges.

**Scaling.** An FDTD run is linear in a source whose amplitude means nothing in
volts, so fields taken straight off the grid are in arbitrary units: fine for
reading a distribution, useless for reading a level. Because the problem is
linear, one multiplication fixes it — fields scale as √P — and the run records
the power the port actually accepted, so any result can be restated at any
drive level:

- **Scale to input power** — enter the accepted power you want the map to
  describe, and the values become real V/m and A/m. Both the field DFT and the
  port DFT use the same unnormalized convention, so the excitation pulse's own
  spectrum cancels exactly in E/√P and the restatement is correct rather than
  approximate. Without usable port data the control says so and the map stays
  in arbitrary units rather than being silently relabelled.
- **Peak / RMS** — the DFT yields the phasor amplitude Ê. Exposure standards
  and field meters are written in RMS, Ê/√2. The factor is trivial, the
  confusion is not, and a result quoted in the wrong one is off by 3 dB.
- **Normalize to peak** — divide through by the strongest point of the map:
  shape without level.
- **Linear or dB** — dB uses 20·log₁₀ (a field quantity, not a power one).
  Tangential E on a perfect conductor is exactly zero, so log(0) is a real
  value here and is floored to the bottom of the window rather than escaping
  into the colour map as a NaN.
- **Range** — automatic tracks each map's own peak, over a dynamic range you
  set in dB (a linear map runs from zero to the peak instead, where a dynamic
  range has nothing to do). Manual fixes the limits, which is the only way two
  frequencies, two runs or two designs can be compared by colour: a hotter map
  then saturates instead of quietly rescaling itself.
- **Multiplier** — a free factor applied last, for anything the model does not
  know about.

The same settings drive the 3D map, its legend and the readouts, so the numbers
beside the surface always describe the surface.

**Cost.** Memory and per-step work both scale with recorded faces × frequencies.
A surface larger than the face limit is decimated across the whole of it — every
nth face, never one face of the model in full and the rest not at all — and the
run reports that it did. Maps are kept for the session rather than written into
the run history: one value per cell face per quantity per frequency is tens of
megabytes on a fine mesh, and re-running is cheaper than carrying that in a
JSON history kept for fifty runs.

### Viewport

SceneKit, rendered on demand. Orbit, pan and zoom; ⌘0 zooms to fit. Framing is
explicit, so an edit never moves the camera.

**View ▸ Appearance** switches the whole app, viewport included, between light
and dark, or leaves it following macOS.

Toggles in the legend:

- **Grid** — reference floor grid
- **Domain** — the simulation bounding box
- **Ports** — lumped ports as a tube with distinctly coloured terminals;
  waveguide ports as a box with a direction arrow
- **Mesh** — the actual Yee grid, sliced on three orthogonal planes through the
  model, with the real cell count. Drawing the full lattice would be unreadable
  and slow; three slices cost `2·(nx+ny+nz)` segments instead of `nx·ny·nz`
- **Far field** — the pattern, with an opacity slider
- **Surface fields** — the field map on the model's metal, with an opacity
  slider and a colour legend

Click to select, shift/⌘-click to extend. Selection is shared with the model
list. Face picking sets port terminals by clicking geometry.

![Half-wave dipole with the domain and grid shown](Images/pov.png)

<sub>A half-wave dipole, with the simulation domain and reference grid.</sub>

![Lumped port drawn across the feed gap](Images/Port.png)

<sub>A lumped port across a dipole's feed gap. The tube spans the terminals;
red marks <em>begin</em>, blue <em>end</em>, since voltage is integrated
begin → end.</sub>

### Files and interchange

| Format | Direction | Purpose |
|---|---|---|
| `.osasfomcad` | read/write | The project. JSON, expressions preserved verbatim |
| v1 prototype JSON | read | Auto-upgraded on open |
| STL (ASCII + binary) | read/write | Geometry interchange |
| Solver deck (JSON) | write | Fully resolved SI setup, for an external solver |
| CSV | write | S11 sweep |
| Touchstone `.s1p` | write | S-parameters with phase |

**Tabs.** Several projects can be open at once, in tabs across the top of the
window. **File ▸ Open… (⌘O)** asks whether the project goes in a new tab or
replaces the one in the current tab; **New (⌘N)** always gets a tab of its own,
and **⌘W** closes one. Each tab keeps its own undo history, camera and results,
and a simulation keeps running while another tab is in front. Closing a tab
asks about unsaved changes, and quitting asks for every tab that has some.

The project file and the solver deck are deliberately different documents: the
project stores **expressions** and is the editable source; the deck stores
**resolved metres** and is a one-way export.

---

## Architecture

Four targets, layered so the model can be driven without a UI.

```text
osasfom_cad          SwiftUI app — views, menus, panels
   │
   ├── osasfom_cadRender    SceneKit scene controller
   │        └── osasfom_cadCore
   ├── osasfom_cadSolver    FDTD engine + CAD bridge
   │        └── osasfom_cadCore
   └── osasfom_cadCore      headless model layer — Foundation only
```

```text
Sources
├── osasfom_cadCore          9 000 lines — no AppKit, no SceneKit
│   ├── Geometry/            Vec3, Axis, Matrix3, BodyBounds, TriangleMesh (+BVH),
│   │                        MeshCSG, ShapeContainment, BodySnapPoint
│   ├── Expressions/         lexer, parser, evaluator, builtins, aggregates
│   ├── Model/               primitives, bodies, transforms, variables,
│   │                        materials, booleans, units
│   ├── Simulation/          domain, boundaries, mesh, ports, monitors, solver
│   ├── Resolve/             expressions → resolved geometry + diagnostics
│   ├── IO/                  project file, legacy import, STL in/out, solver deck
│   └── Document/            document, snapshot undo, open tabs, recent projects
├── osasfom_cadRender        1 100 lines — scene reconciliation, geometry factory
├── osasfom_cadSolver        5 000 lines — Yee engine, mesher, ports, far field,
│                            surface fields
└── osasfom_cad              5 800 lines — SwiftUI
```

**The pipeline.**

```
CADModelState  (expressions, the editable truth)
      │  ModelResolver
      ▼
ResolvedModel  (numbers + diagnostics)
      │  GridMesher              → Yee grid lines, metres
      │  CADMaterialProvider     → ε, µ, κ, σ at a point
      ▼
Operator.calcECOperator()        → per-edge update coefficients
      │  Engine.make(op:)
      ▼
engine.iterateTS(n)              → volt / curr marched in leapfrog
      │  EngineExtension hooks   → ports, far-field surface DFT
      ▼
PortSpectrum (DFT) → S11, Zin;  NearFieldToFarField → patterns
```

**Key design decisions**

*Expressions are the model.* `CADModelState` holds source text.
`ModelResolver` turns it into a `ResolvedModel` of plain numbers plus
diagnostics attached to the field that caused them. Nothing downstream sees an
expression.

*One authority for geometry.* `ShapeContainment` answers "is this point inside
this body", booleans included, analytically. The FDTD material lookup samples
it, and `BodyMesh` builds display triangles from the same shapes, so the
viewport and the physics cannot drift apart.

*Core is headless.* Foundation only. It can be driven from a command-line
mesher or harness, and it is where most of the tests live.

*The solver is a real port.* `osasfom_cadSolver` is a Swift port of openEMS's
Yee-grid `Engine`/`Operator` core, plus a bridge that meshes a `ResolvedModel`
and drives it. Ports and the far-field recorder are `EngineExtension`s, the
same seam openEMS uses.

*Undo is snapshot-based.* Each edit pushes a document snapshot; keystrokes in
one field coalesce into a single step via a coalescing key.

---

## Accuracy: what to trust

Honest notes on where the numbers are solid and where they are not.

**Reliable.** Mesh generation and snapping; the expression system; boolean
geometry; point-in-solid, including imported meshes; resonant frequency and
S11 shape for well-meshed models; mode geometry, cutoff and dispersion for
waveguide ports; passivity, tested against a sealed lossless box (|S11| = 0 dB)
and a waveguide in every orientation. Port voltage and current are half a
timestep apart in a leap-frog scheme and are transformed on their own clocks.

**Known limitations.**

*Every absorbing layer weakens at grazing incidence.* The boundary is a
convolutional PML. At the default 8 cells it returned less than −55 dB of a
waveguide mode across WR-90's band and less than −65 dB of an open-space
source's field, including in domains a small fraction of a wavelength across. A
waveguide mode close to cutoff runs almost parallel to the layer and comes back
stronger: −49 dB at 7 % above it.

*The far field needs a closed surface around the antenna.* It is recorded on a
box two cells inside the PML thickness on **every** face, so a model standing on
an Electric or Magnetic wall is cut by it, and the wall's mirror image is not
added. Use an open domain with a real ground plane for patterns and gain.

*Periodic boundaries are not implemented* — a face set to Periodic is
simulated as an electric wall, and the model warns about it.

*Field monitors are not recorded* — they exist in the model and the exported
deck, but the solver does not sample them.

*Metal is a boundary condition on grid edges.* An edge is perfect conductor
when its midpoint lies in PEC or in a metal (σ/ωε ≥ 10⁵ at the top of the
band), the rule openEMS uses, and metal takes no part in the volume averaging,
so it never makes the edges beside it conductive. Zero-thickness sheets are
imposed the same way on the edges in their plane. Any other material too lossy
for the update to represent is forced to zero, which is the correct limit.
Finite conductors are therefore lossless: copper and PEC give the same result.

*Numeric transforms quantise to `%.6f`* — a micrometre in a millimetre project
— because placements round-trip through expression text. This is why
translation composes symbolically instead of resolving.

**Scale.** A monolithic run is practical into the low millions of cells. Beyond
that, memory (≈144 B/cell for the stepping arrays, plus setup scratch) and time
become the limit. Large arrays should be handled by unit-cell analysis with
electric/magnetic symmetry walls rather than brute force.

---

## Testing

```bash
swift test -c release
```

Roughly 300 tests across the three test targets, about 6 000 lines — a third of
the source. The bias is deliberate: in a solver, a wrong answer looks exactly
like a right one, so tests assert physical invariants rather than return
values. Examples that have each caught a real bug:

- an imported STL box must voxelise identically to a declared box of the same
  size, across thousands of sample points
- containment must not change with tessellation density
- a passive port can never reflect more power than it receives
- BVH query cost must not scale with triangle count
- a stricter energy-decay target can never be reached sooner than a looser one
- mirroring a body twice must return it exactly where it started

---

## Licence and credits

**GPLv3** — see [LICENSE](LICENSE).

This project builds on existing open-source work:

- [openEMS](https://github.com/thliebig/openEMS) — the FDTD `Engine`/`Operator`
  core is a Swift port of openEMS's, and the reference for port and excitation
  behaviour.
- [CSXCAD](https://github.com/thliebig/CSXCAD) — reference for geometry and
  mesh handling; the CAD layer here replaces it.

Antenna design formulas follow Balanis, *Antenna Theory: Analysis and Design*,
chapter 14 (rectangular microstrip patch), cited by equation number in the
example projects.
