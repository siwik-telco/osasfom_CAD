import Foundation
import osasfom_cadCore

// MARK: - Results

/// One recorded face of the model's surface: where it is and how big, with
/// no field data of its own.
///
/// Geometry is kept apart from values because one surface carries three
/// quantities at every frequency, and duplicating the positions per quantity
/// per frequency would multiply the largest part of the result by six.
public struct SurfaceFieldSample: Sendable {
    /// Centre of the face, metres, in solver coordinates.
    public let center: Vec3
    public let normal: Axis
    /// Half-width along `normal.perpendicular.0`, metres.
    public let halfExtent1: Double
    /// Half-width along `normal.perpendicular.1`, metres.
    public let halfExtent2: Double
    /// A face with free space on both sides — an infinitely thin conductor.
    /// It carries current on both faces and is drawn on both.
    public let isTwoSided: Bool

    public init(
        center: Vec3,
        normal: Axis,
        halfExtent1: Double,
        halfExtent2: Double,
        isTwoSided: Bool
    ) {
        self.center = center
        self.normal = normal
        self.halfExtent1 = halfExtent1
        self.halfExtent2 = halfExtent2
        self.isTwoSided = isTwoSided
    }
}

/// E, H and surface current over the model's surface at one frequency.
///
/// Magnitudes only — the phasor's amplitude, SI, as simulated. Phase is
/// dropped on purpose: it would triple the size of the largest result the
/// program produces to serve an animation this feature does not offer, and
/// what a surface map is read for is where the field is strong, not what it
/// is doing at t = 0.
public struct SurfaceFieldMap: Sendable {
    /// Identity of this particular recording, so a view can tell whether the
    /// map it is looking at is the one it drew last time without comparing
    /// tens of thousands of values.
    public let identity = UUID()
    public let hertz: Double
    public let samples: [SurfaceFieldSample]
    /// |E| at each sample, V/m.
    public let electricField: [Double]
    /// |H| at each sample, A/m.
    public let magneticField: [Double]
    /// |J_s| at each sample, A/m.
    public let surfaceCurrent: [Double]
    /// Power the port accepted at this frequency, W. What lets the map be
    /// restated at a chosen drive level; `nil` leaves it in arbitrary units.
    public let acceptedPowerWatts: Double?

    public init(
        hertz: Double,
        samples: [SurfaceFieldSample],
        electricField: [Double],
        magneticField: [Double],
        surfaceCurrent: [Double],
        acceptedPowerWatts: Double?
    ) {
        self.hertz = hertz
        self.samples = samples
        self.electricField = electricField
        self.magneticField = magneticField
        self.surfaceCurrent = surfaceCurrent
        self.acceptedPowerWatts = acceptedPowerWatts
    }

    public var isEmpty: Bool { samples.isEmpty }

    public func magnitudes(_ quantity: SurfaceFieldQuantity) -> [Double] {
        switch quantity {
        case .electricField: return electricField
        case .magneticField: return magneticField
        case .surfaceCurrent: return surfaceCurrent
        }
    }

    /// The strongest sample of `quantity`, and where it is — the number and
    /// the place a surface map is usually read for.
    public func peak(_ quantity: SurfaceFieldQuantity) -> (magnitude: Double, position: Vec3)? {
        let values = magnitudes(quantity)
        guard let index = values.indices.max(by: { values[$0] < values[$1] }),
              values[index].isFinite, values[index] > 0
        else { return nil }
        return (values[index], samples[index].center)
    }

    /// The drawable faces, converted from the solver's metres into project
    /// units so the map lands on the model in the viewport.
    public func faces(quantity: SurfaceFieldQuantity, unit: LengthUnit) -> [SurfaceFieldFace] {
        let values = magnitudes(quantity)
        return samples.indices.map { index in
            let sample = samples[index]
            return SurfaceFieldFace(
                center: Vec3(
                    x: unit.fromMeters(sample.center.x),
                    y: unit.fromMeters(sample.center.y),
                    z: unit.fromMeters(sample.center.z)
                ),
                normal: sample.normal,
                halfExtent1: unit.fromMeters(sample.halfExtent1),
                halfExtent2: unit.fromMeters(sample.halfExtent2),
                isTwoSided: sample.isTwoSided,
                magnitude: index < values.count ? values[index] : 0
            )
        }
    }
}

// MARK: - Recorder

/// Records E, H and surface current on the model's own surface, as a running
/// DFT taken while the run steps.
///
/// **What counts as the surface.** Not the CAD bodies — the grid. After
/// `calcECOperator()` every edge the solver treats as metal has had its
/// update coefficients zeroed, whether it got there by volume averaging, by
/// being too lossy to step, or by being an edge of an infinitely thin sheet.
/// Reading metal back off those coefficients therefore finds exactly what the
/// simulation actually contains, including the zero-thickness patches a
/// geometric test would miss entirely, and it cannot drift from the physics
/// the way a second geometry traversal would.
///
/// **What is sampled.** A cell face whose four in-plane edges are all metal,
/// with at least one of the two cells it separates not solid metal — that
/// last condition is what keeps the interior faces of a thick conductor,
/// where there is nothing to see, out of the map.
///
/// **What is recorded.** Nine raw degrees of freedom per face: the two
/// in-plane E edges, the normal E edge on each side, the normal H at the face
/// centre, and the two tangential H components on each side. Everything
/// displayed is derived from those afterwards, so the per-step cost is nine
/// reads and no geometry.
public final class SurfaceFieldRecorder: EngineExtension {
    /// Below the ports and the far-field surface: this only reads, and reads
    /// last, so it sees the step exactly as it ends.
    public let priority = 40
    public let extensionName: String

    /// Slots in the per-sample accumulator, in the order they are read.
    /// The first four are E-timed, the last five H-timed.
    private enum Slot {
        static let eTangent1 = 0
        static let eTangent2 = 1
        static let eNormalAbove = 2
        static let eNormalBelow = 3
        static let hNormal = 4
        static let hTangent1Above = 5
        static let hTangent2Above = 6
        static let hTangent1Below = 7
        static let hTangent2Below = 8
        static let count = 9
        /// How many of the leading slots come from `volt`.
        static let electricCount = 4
    }

    /// Per-sample edge lengths, so the division from integrated quantities
    /// back to field strengths happens once at the end rather than nine times
    /// a step.
    struct Lengths {
        let eTangent1: Double
        let eTangent2: Double
        let eNormalAbove: Double
        let eNormalBelow: Double
        let hNormal: Double
        let hTangent1: Double
        let hTangent2: Double
    }

    private let handle: EngineHandle
    private unowned let op: Operator
    public let frequenciesHertz: [Double]
    public let samples: [SurfaceFieldSample]
    private let lengths: [Lengths]
    /// `Slot.count` storage offsets per sample, resolved once.
    private let offsets: [Int]
    /// Per frequency, `2 * Slot.count` accumulated doubles per sample:
    /// real then imaginary, slot-major within a sample.
    private var accumulators: [[Double]]
    private var stepIndex = 0

    /// Read from the operator rather than captured: the extension is built
    /// before the timestep is derived, and a snapshot of zero would multiply
    /// every DFT sample by nothing.
    private var timeStepSeconds: Double { op.dT }

    init(
        name: String,
        handle: EngineHandle,
        op: Operator,
        surface: Surface,
        frequenciesHertz: [Double]
    ) {
        self.extensionName = name
        self.handle = handle
        self.op = op
        self.samples = surface.samples
        self.lengths = surface.lengths
        self.offsets = surface.offsets
        self.frequenciesHertz = frequenciesHertz
        self.accumulators = frequenciesHertz.map { _ in
            [Double](repeating: 0, count: 2 * Slot.count * surface.samples.count)
        }
    }

    // MARK: Recording

    public func doPreVoltageUpdates() {}
    public func doPostVoltageUpdates() {}
    public func apply2Voltages() {}
    public func doPreCurrentUpdates() {}
    public func apply2Current() {}

    /// Sampled once per timestep, after both half-updates, so E and H are as
    /// close to co-timed as a leap-frog scheme allows.
    public func doPostCurrentUpdates() {
        guard let engine = handle.engine, !samples.isEmpty else { return }
        let dt = timeStepSeconds
        let time = Double(stepIndex) * dt
        stepIndex += 1

        let volt = engine.volt
        let curr = engine.curr
        let sampleCount = samples.count

        for frequencyIndex in frequenciesHertz.indices {
            let frequency = frequenciesHertz[frequencyIndex]
            let phase = -2 * Double.pi * frequency * time
            let eCos = cos(phase) * dt
            let eSin = sin(phase) * dt

            // H trails E by half a timestep in a leap-frog update. The error
            // is under a degree at a normal FDTD step, but it costs one
            // rotation to remove rather than leaving a known bias in the E/H
            // balance — and the surface current is read straight off H.
            let halfStep = -Double.pi * frequency * dt
            let hCos = cos(phase + halfStep) * dt
            let hSin = sin(phase + halfStep) * dt

            accumulators[frequencyIndex].withUnsafeMutableBufferPointer { accumulator in
                offsets.withUnsafeBufferPointer { offset in
                    for sample in 0..<sampleCount {
                        let offsetBase = sample * Slot.count
                        let accumulatorBase = sample * 2 * Slot.count

                        for slot in 0..<Slot.electricCount {
                            let value = volt[flat: offset[offsetBase + slot]]
                            accumulator[accumulatorBase + 2 * slot] += value * eCos
                            accumulator[accumulatorBase + 2 * slot + 1] += value * eSin
                        }
                        for slot in Slot.electricCount..<Slot.count {
                            let value = curr[flat: offset[offsetBase + slot]]
                            accumulator[accumulatorBase + 2 * slot] += value * hCos
                            accumulator[accumulatorBase + 2 * slot + 1] += value * hSin
                        }
                    }
                }
            }
        }
    }

    // MARK: Transform

    /// Turns the accumulated coefficients into magnitudes.
    ///
    /// - `E`: the two in-plane components, plus the normal component taken
    ///   from whichever side of the face is not inside metal. "Not inside" is
    ///   decided by magnitude rather than by geometry, which is both simpler
    ///   and right in the one case geometry gets wrong — an infinitely thin
    ///   sheet, where neither side is inside anything.
    /// - `H`: the normal component at the face centre, plus the tangential
    ///   pair from the stronger side, for the same reason.
    /// - `J_s`: from `n̂ × (H_above − H_below)`, the boundary condition
    ///   itself. On a thick conductor H inside is zero and the jump reduces
    ///   to `n̂ × H_outside`; on a sheet both sides contribute. One expression
    ///   covers both, which is why the jump is recorded rather than one side.
    func map(frequencyIndex: Int, acceptedPowerWatts: Double?) -> SurfaceFieldMap {
        let accumulator = accumulators[frequencyIndex]
        var electric = [Double](repeating: 0, count: samples.count)
        var magnetic = [Double](repeating: 0, count: samples.count)
        var current = [Double](repeating: 0, count: samples.count)

        for index in samples.indices {
            let base = index * 2 * Slot.count
            let length = lengths[index]

            /// The magnitude of one slot's phasor, divided back to a field
            /// strength. A zero length means the edge does not exist, and
            /// zero is the honest value there.
            func magnitude(_ slot: Int, _ edgeLength: Double) -> Double {
                guard edgeLength > 0 else { return 0 }
                let real = accumulator[base + 2 * slot]
                let imaginary = accumulator[base + 2 * slot + 1]
                return (real * real + imaginary * imaginary).squareRoot() / edgeLength
            }

            /// The magnitude of the difference between two slots — the jump
            /// across the face. Taken on the complex values, not on their
            /// magnitudes: two equal-magnitude fields in antiphase differ by
            /// twice either, and subtracting magnitudes would report zero.
            func jumpMagnitude(_ above: Int, _ below: Int, _ edgeLength: Double) -> Double {
                guard edgeLength > 0 else { return 0 }
                let real = accumulator[base + 2 * above] - accumulator[base + 2 * below]
                let imaginary = accumulator[base + 2 * above + 1] - accumulator[base + 2 * below + 1]
                return (real * real + imaginary * imaginary).squareRoot() / edgeLength
            }

            let eTangent1 = magnitude(Slot.eTangent1, length.eTangent1)
            let eTangent2 = magnitude(Slot.eTangent2, length.eTangent2)
            let eNormal = max(
                magnitude(Slot.eNormalAbove, length.eNormalAbove),
                magnitude(Slot.eNormalBelow, length.eNormalBelow)
            )
            electric[index] = (eTangent1 * eTangent1 + eTangent2 * eTangent2 + eNormal * eNormal).squareRoot()

            let hAbove1 = magnitude(Slot.hTangent1Above, length.hTangent1)
            let hAbove2 = magnitude(Slot.hTangent2Above, length.hTangent2)
            let hBelow1 = magnitude(Slot.hTangent1Below, length.hTangent1)
            let hBelow2 = magnitude(Slot.hTangent2Below, length.hTangent2)
            let hNormal = magnitude(Slot.hNormal, length.hNormal)
            let tangential = max(
                (hAbove1 * hAbove1 + hAbove2 * hAbove2).squareRoot(),
                (hBelow1 * hBelow1 + hBelow2 * hBelow2).squareRoot()
            )
            magnetic[index] = (hNormal * hNormal + tangential * tangential).squareRoot()

            // |n̂ × ΔH| = |ΔH_tangential|: the cross product with a unit
            // normal rotates the tangential pair and swaps a sign, and
            // neither changes its length.
            let jump1 = jumpMagnitude(Slot.hTangent1Above, Slot.hTangent1Below, length.hTangent1)
            let jump2 = jumpMagnitude(Slot.hTangent2Above, Slot.hTangent2Below, length.hTangent2)
            current[index] = (jump1 * jump1 + jump2 * jump2).squareRoot()
        }

        return SurfaceFieldMap(
            hertz: frequenciesHertz[frequencyIndex],
            samples: samples,
            electricField: electric,
            magneticField: magnetic,
            surfaceCurrent: current,
            acceptedPowerWatts: acceptedPowerWatts
        )
    }
}

// MARK: - Surface construction

extension SurfaceFieldRecorder {

    /// The sample set, and what had to be given up to fit it in the budget.
    struct Surface {
        let samples: [SurfaceFieldSample]
        let lengths: [Lengths]
        let offsets: [Int]
        /// Faces found before decimation, when more were found than the
        /// budget allows. `nil` when everything found is recorded.
        let discardedFrom: Int?
    }

    /// Finds the model's surface on the finished grid.
    ///
    /// Must be called **after** `calcECOperator()`: metal is decided in
    /// `calcPEC()`, which that runs, and before it every edge still looks
    /// like free space. Called before it, this returns an empty surface —
    /// which is why the caller checks and says so rather than showing an
    /// empty map.
    ///
    /// `marginCells` keeps the search away from the domain faces. Edges there
    /// have no length, or have been zeroed for the boundary condition, and
    /// either way read as metal; the absorbing layer is inside that margin
    /// too, and a model reaching into it is refused before a run starts.
    static func makeSurface(
        op: Operator,
        marginCells: Int,
        maximumSampleCount: Int
    ) -> Surface {
        let counts = (op.numLines.0, op.numLines.1, op.numLines.2)
        let margin = max(marginCells, 1)
        guard counts.0 > 2 * margin + 2, counts.1 > 2 * margin + 2, counts.2 > 2 * margin + 2 else {
            return Surface(samples: [], lengths: [], offsets: [], discardedFrom: nil)
        }

        func count(_ axis: Int) -> Int {
            switch axis {
            case 0: return counts.0
            case 1: return counts.1
            default: return counts.2
            }
        }

        /// An E edge the solver will never step: both of its update
        /// coefficients are zero, which `calcPEC` does to metal and
        /// `calcECOperator` does to an edge with no capacitance to step.
        @inline(__always)
        func isMetalEdge(_ direction: Int, _ pos: (Int, Int, Int)) -> Bool {
            op.getVV(direction, pos.0, pos.1, pos.2) == 0 && op.getVI(direction, pos.0, pos.1, pos.2) == 0
        }

        @inline(__always)
        func shifted(_ pos: (Int, Int, Int), _ axis: Int, _ delta: Int) -> (Int, Int, Int) {
            var result = pos
            switch axis {
            case 0: result.0 += delta
            case 1: result.1 += delta
            default: result.2 += delta
            }
            return result
        }

        /// The four in-plane edges of the face at `pos` normal to `normal`.
        @inline(__always)
        func isMetalFace(_ normal: Int, _ pos: (Int, Int, Int)) -> Bool {
            let t1 = (normal + 1) % 3
            let t2 = (normal + 2) % 3
            return isMetalEdge(t1, pos)
                && isMetalEdge(t1, shifted(pos, t2, 1))
                && isMetalEdge(t2, pos)
                && isMetalEdge(t2, shifted(pos, t1, 1))
        }

        /// Whether the cell whose lowest corner is `pos` is solid metal: all
        /// twelve of its edges are. Used only to reject faces buried inside a
        /// thick conductor, where there is no field to show.
        @inline(__always)
        func isSolidCell(_ pos: (Int, Int, Int)) -> Bool {
            for direction in 0..<3 {
                let a = (direction + 1) % 3
                let b = (direction + 2) % 3
                if !isMetalEdge(direction, pos) { return false }
                if !isMetalEdge(direction, shifted(pos, a, 1)) { return false }
                if !isMetalEdge(direction, shifted(pos, b, 1)) { return false }
                if !isMetalEdge(direction, shifted(shifted(pos, a, 1), b, 1)) { return false }
            }
            return true
        }

        // Found first, decimated second: which faces survive a budget cut has
        // to be decided over the whole surface, or one face of the model
        // would be recorded in full and the rest not at all.
        var found: [(normal: Int, pos: (Int, Int, Int))] = []
        for normal in 0..<3 {
            let t1 = (normal + 1) % 3
            let t2 = (normal + 2) % 3
            for plane in margin..<(count(normal) - margin) {
                for i in margin..<(count(t1) - margin) {
                    for j in margin..<(count(t2) - margin) {
                        var pos = (0, 0, 0)
                        pos = set(pos, normal, plane)
                        pos = set(pos, t1, i)
                        pos = set(pos, t2, j)
                        guard isMetalFace(normal, pos) else { continue }
                        // The face separates the cell below the plane from
                        // the one above; buried between two solid cells,
                        // there is nothing on it to record.
                        let below = shifted(pos, normal, -1)
                        if isSolidCell(below) && isSolidCell(pos) { continue }
                        found.append((normal, pos))
                    }
                }
            }
        }

        let stride = found.count > maximumSampleCount
            ? Int((Double(found.count) / Double(maximumSampleCount)).rounded(.up))
            : 1
        let kept = stride > 1 ? Swift.stride(from: 0, to: found.count, by: stride).map { found[$0] } : found

        var samples: [SurfaceFieldSample] = []
        var lengths: [Lengths] = []
        var offsets: [Int] = []
        samples.reserveCapacity(kept.count)
        lengths.reserveCapacity(kept.count)
        offsets.reserveCapacity(kept.count * Slot.count)

        for face in kept {
            let normal = face.normal
            let pos = face.pos
            let t1 = (normal + 1) % 3
            let t2 = (normal + 2) % 3
            let below = shifted(pos, normal, -1)

            let width1 = op.getEdgeLength(t1, pos)
            let width2 = op.getEdgeLength(t2, pos)
            guard width1 > 0, width2 > 0 else { continue }

            var center = Vec3.zero
            center[axis(normal)] = op.getDiscLine(normal, component(pos, normal)) * op.gridDelta
            center[axis(t1)] = op.getDiscLine(t1, component(pos, t1), dualMesh: true) * op.gridDelta
            center[axis(t2)] = op.getDiscLine(t2, component(pos, t2), dualMesh: true) * op.gridDelta

            samples.append(
                SurfaceFieldSample(
                    center: center,
                    normal: axis(normal),
                    halfExtent1: width1 / 2,
                    halfExtent2: width2 / 2,
                    isTwoSided: !isSolidCell(below) && !isSolidCell(pos)
                )
            )

            lengths.append(
                Lengths(
                    eTangent1: width1,
                    eTangent2: width2,
                    eNormalAbove: op.getEdgeLength(normal, pos),
                    eNormalBelow: op.getEdgeLength(normal, below),
                    hNormal: op.getEdgeLength(normal, pos, dualMesh: true),
                    hTangent1: op.getEdgeLength(t1, pos, dualMesh: true),
                    hTangent2: op.getEdgeLength(t2, pos, dualMesh: true)
                )
            )

            // `volt` and `curr` share one layout — both are FDTDArrays over
            // the same grid — so one offset serves for either.
            func offset(_ direction: Int, _ at: (Int, Int, Int)) -> Int {
                FDTDArray.offset(numLines: op.numLines, direction, at.0, at.1, at.2)
            }
            // In `Slot` order — the inner loop walks these positionally, so
            // the order here is the only thing that says which is which.
            offsets.append(offset(t1, pos))         // eTangent1
            offsets.append(offset(t2, pos))         // eTangent2
            offsets.append(offset(normal, pos))     // eNormalAbove
            offsets.append(offset(normal, below))   // eNormalBelow
            offsets.append(offset(normal, pos))     // hNormal
            offsets.append(offset(t1, pos))         // hTangent1Above
            offsets.append(offset(t2, pos))         // hTangent2Above
            offsets.append(offset(t1, below))       // hTangent1Below
            offsets.append(offset(t2, below))       // hTangent2Below
        }

        return Surface(
            samples: samples,
            lengths: lengths,
            offsets: offsets,
            discardedFrom: stride > 1 ? found.count : nil
        )
    }

    private static func set(_ pos: (Int, Int, Int), _ axis: Int, _ value: Int) -> (Int, Int, Int) {
        var result = pos
        switch axis {
        case 0: result.0 = value
        case 1: result.1 = value
        default: result.2 = value
        }
        return result
    }

    private static func component(_ pos: (Int, Int, Int), _ axis: Int) -> Int {
        switch axis {
        case 0: return pos.0
        case 1: return pos.1
        default: return pos.2
        }
    }

    private static func axis(_ index: Int) -> Axis {
        switch index {
        case 0: return .x
        case 1: return .y
        default: return .z
        }
    }
}
