import Foundation

/// Which faces of the domain absorb, and how thick the layer is.
///
/// The layer only absorbs — what ends the domain behind it is the wall
/// `Operator.applyElectricBC` puts on that face.
public struct AbsorbingBoundarySettings {
    /// `[xMin, xMax, yMin, yMax, zMin, zMax]`; true = that face is absorbing.
    public var absorbingFaces: [Bool]
    /// Thickness in cells, cut from the outermost cells of the domain.
    public var cellCount: Int

    public init(absorbingFaces: [Bool], cellCount: Int) {
        precondition(absorbingFaces.count == 6)
        self.absorbingFaces = absorbingFaces
        self.cellCount = max(0, cellCount)
    }
}

/// The absorbing boundary: a convolutional perfectly matched layer (Roden and
/// Gedney, 2000).
///
/// Inside the layer the coordinate normal to the face is stretched by
///
///     s = 1 + σ / (α + jωε₀)
///
/// which leaves the wave impedance alone at every angle and frequency, so in
/// the continuum nothing reflects off the layer's front at all; what is left
/// is discretisation error and whatever survives the round trip to the wall
/// behind it. Only derivatives along the normal change. In the time domain the
/// stretch is a convolution with a decaying exponential, which needs one stored
/// value per field component and cell:
///
///     ψ ← b·ψ + c·Δ,    b = e^−(σ+α)Δt/ε₀,    c = σ/(σ+α)·(b − 1)
///
/// with Δ the ordinary difference along the normal, and ψ added to it. Because
/// ψ enters through the edge's own update coefficient, the layer works in
/// whatever fills it — substrate, lossy material, metal — without being told.
///
/// This replaced a graded lossy layer with matched electric and magnetic
/// conductivity. That one is reflectionless only head-on: a TE₁₀ mode in WR-90,
/// two plane waves at 33–55° to the axis, came back at −9 to −15 dB, and making
/// it thicker barely helped. The same 8 cells now return less than −55 dB.
///
/// Part of `Engine`'s update rather than an `EngineExtension` because of when it
/// has to run: an upper magnetic wall copies H across itself straight after the
/// current update, before any extension is called, and has to copy the corrected
/// values.
final class ConvolutionalPML {

    /// Exponent the loss rises with, from the layer's front to the wall.
    private static let gradingOrder = 3.0

    /// Peak loss as a fraction of (m + 1)/(ηΔ), Gedney's estimate of the most a
    /// mesh of cell size Δ can carry before its own steps reflect.
    private static let lossFraction = 0.8

    /// Peak of the frequency shift α, in units of ε₀c divided by the layer's
    /// thickness.
    ///
    /// Without it s blows up towards low frequency and the layer turns into a
    /// mirror for the evanescent near field, which is most of what reaches it
    /// when the domain is small against the wavelength. How fast such fields
    /// decay is set by the size of things, not by the frequency, so α is tied
    /// to the thickness; a fixed value suits only one scale of model.
    ///
    /// Chosen by measurement, with the other two constants, over a waveguide in
    /// air and in εr 4.4 and a current element in open space with layers from
    /// λ/2.5 down to λ/190 thick: 0.4 kept the worst of them at −49 dB, just
    /// above cutoff, and the rest between −59 and −85 dB. At half of it the
    /// thin layers lost some 20 dB; at twice, the dielectric guide did.
    private static let shiftFraction = 0.4

    /// The recursion's constants on one grid plane, or half-plane, of a layer.
    private struct Step {
        let index: Int
        let decay: Double
        let gain: Double
    }

    /// One face's layer.
    private final class Slab {
        let axis: Int
        /// Planes carrying tangential E, at consecutive indices.
        let electric: UnsafeMutableBufferPointer<Step>
        /// Half-planes carrying tangential H, at consecutive indices.
        let magnetic: UnsafeMutableBufferPointer<Step>
        /// ψ, two components per cell. Raw memory, like the constants above,
        /// for the reason `FDTDArray` gives: every core is in here at once.
        let electricMemory: UnsafeMutableBufferPointer<Double>
        let magneticMemory: UnsafeMutableBufferPointer<Double>

        init(axis: Int, electric: [Step], magnetic: [Step], cellsPerPlane: Int) {
            self.axis = axis
            self.electric = .allocate(capacity: electric.count)
            self.magnetic = .allocate(capacity: magnetic.count)
            _ = self.electric.initialize(from: electric)
            _ = self.magnetic.initialize(from: magnetic)
            electricMemory = .allocate(capacity: 2 * cellsPerPlane * electric.count)
            magneticMemory = .allocate(capacity: 2 * cellsPerPlane * magnetic.count)
            electricMemory.initialize(repeating: 0)
            magneticMemory.initialize(repeating: 0)
        }

        deinit {
            electric.deallocate()
            magnetic.deallocate()
            electricMemory.deallocate()
            magneticMemory.deallocate()
        }
    }

    private let op: Operator
    private let numLines: [Int]
    /// Distance in storage between neighbours along each axis.
    private let stride: [Int]
    private let slabs: [Slab]

    /// `nil` when the operator asks for no absorbing face. Needs the timestep,
    /// so build it after `Operator.calcECOperator()`.
    init?(op: Operator) {
        guard let settings = op.absorbingBoundary, settings.cellCount > 0, op.dT > 0 else { return nil }
        let numLines = [op.numLines.0, op.numLines.1, op.numLines.2]

        var slabs: [Slab] = []
        for axis in 0..<3 {
            let last = numLines[axis] - 1
            let lower = settings.absorbingFaces[2 * axis]
            let upper = settings.absorbingFaces[2 * axis + 1]
            // Two layers may meet in the middle but not overlap.
            let thickness = min(settings.cellCount, lower && upper ? last / 2 : last - 1)
            guard thickness > 0 else { continue }
            for (isAbsorbing, isUpper) in [(lower, false), (upper, true)] where isAbsorbing {
                slabs.append(
                    Self.makeSlab(op: op, axis: axis, isUpper: isUpper, thickness: thickness, numLines: numLines)
                )
            }
        }
        guard !slabs.isEmpty else { return nil }

        self.op = op
        self.numLines = numLines
        self.stride = [3 * numLines[1] * numLines[2], 3 * numLines[2], 3]
        self.slabs = slabs
    }

    private static func makeSlab(
        op: Operator,
        axis: Int,
        isUpper: Bool,
        thickness: Int,
        numLines: [Int]
    ) -> Slab {
        let last = numLines[axis] - 1
        let lines = (0...last).map { op.getDiscLine(axis, $0) * op.gridDelta }
        let wall = isUpper ? lines[last] : lines[0]
        let front = isUpper ? lines[last - thickness] : lines[thickness]
        let depth = abs(wall - front)

        // Both peaks come from the cells of *this* layer: a board meshed finely
        // through its substrate and coarsely out in the padding has cells an
        // order of magnitude apart on different faces.
        let impedance = (FDTDConstants.MUE0 / FDTDConstants.EPS0).squareRoot()
        let meanCell = depth / Double(thickness)
        let peakLoss = lossFraction * (gradingOrder + 1) / (impedance * meanCell)
        let peakShift = shiftFraction * FDTDConstants.EPS0 * FDTDConstants.C0 / depth

        func step(_ index: Int, at position: Double) -> Step {
            // 0 on the layer's front, 1 on the wall. E lives on the lines and H
            // halfway between them, and each takes the profile where it is:
            // giving both the value on the line is what made the old layer
            // reflect differently on opposite faces.
            let x = min(max(abs(position - front) / depth, 0), 1)
            let loss = peakLoss * pow(x, gradingOrder)
            let shift = peakShift * (1 - x)
            let decay = exp(-(loss + shift) * op.dT / FDTDConstants.EPS0)
            return Step(index: index, decay: decay, gain: loss / (loss + shift) * (decay - 1))
        }

        // Neither the front plane, where the loss is zero, nor the outermost
        // line, where the wall holds tangential E at zero, needs correcting.
        let planes = isUpper ? (last - thickness + 1)..<last : 1..<thickness
        let halves = isUpper ? (last - thickness)..<last : 0..<thickness
        return Slab(
            axis: axis,
            electric: planes.map { step($0, at: lines[$0]) },
            magnetic: halves.map { step($0, at: (lines[$0] + lines[$0 + 1]) / 2) },
            cellsPerPlane: numLines[(axis + 1) % 3] * numLines[(axis + 2) % 3]
        )
    }

    // MARK: - Stepping

    // One x plane at a time, called by `Engine` straight after its own update of
    // that plane, on whichever core did it. The plane is still in that core's
    // cache then, and memory traffic is most of what a second pass would cost.
    // Safe across cores for the same reason the update is: a plane writes only
    // its own cells and memory, and reads neighbours only from the other field.

    /// Adds the layers' share to E on x plane `x`.
    func correctVoltages(_ volt: FDTDArray, curr: FDTDArray, plane x: Int) {
        let coefficient: FDTDArray = op.vi
        for slab in slabs {
            correct(
                volt.base, from: curr.base, by: coefficient.base, towards: -1,
                axis: slab.axis, steps: slab.electric, memory: slab.electricMemory, x: x
            )
        }
    }

    /// Adds the layers' share to H on x plane `x`.
    func correctCurrents(_ curr: FDTDArray, volt: FDTDArray, plane x: Int) {
        let coefficient: FDTDArray = op.iv
        for slab in slabs {
            correct(
                curr.base, from: volt.base, by: coefficient.base, towards: 1,
                axis: slab.axis, steps: slab.magnetic, memory: slab.magneticMemory, x: x
            )
        }
    }

    /// One layer's correction on one x plane.
    private func correct(
        _ target: UnsafeMutablePointer<Double>,
        from source: UnsafeMutablePointer<Double>,
        by coefficient: UnsafeMutablePointer<Double>,
        towards direction: Int,
        axis: Int,
        steps: UnsafeMutableBufferPointer<Step>,
        memory: UnsafeMutableBufferPointer<Double>,
        x: Int
    ) {
        guard let firstStep = steps.first, let memory = memory.baseAddress else { return }
        let ny = numLines[1], nz = numLines[2]
        let q = (axis + 1) % 3, r = (axis + 2) % 3
        let hop = direction * stride[axis]

        @inline(__always)
        func run(from cell: Int, slot: Int, count: Int, _ step: Step) {
            Self.correctRun(
                count, step,
                targetQ: target + cell + q, targetR: target + cell + r,
                sourceQ: source + cell + q, sourceR: source + cell + r,
                coefficientQ: coefficient + cell + q, coefficientR: coefficient + cell + r,
                hop: hop, memory: memory + slot
            )
        }

        switch axis {
        case 0:
            let plane = x - firstStep.index
            guard plane >= 0, plane < steps.count else { return }
            run(from: x * stride[0], slot: 2 * plane * ny * nz, count: ny * nz, steps[plane])
        case 1:
            for (row, step) in steps.enumerated() {
                run(
                    from: x * stride[0] + step.index * stride[1],
                    slot: 2 * (x * steps.count + row) * nz, count: nz, step
                )
            }
        default:
            for y in 0..<ny {
                let line = x * stride[0] + y * stride[1]
                for (offset, step) in steps.enumerated() {
                    run(
                        from: line + 3 * step.index,
                        slot: 2 * ((x * ny + y) * steps.count + offset), count: 1, step
                    )
                }
            }
        }
    }

    /// `count` cells in a row along z, sharing one `Step`.
    ///
    /// The curls of E and H are mirror images. With (n, q, r) a cyclic triple
    /// and n the layer's normal, the terms that carry ∂/∂n are
    ///
    ///     E_q: −∂H_r    E_r: +∂H_q    H_q: +∂E_r    H_r: −∂E_q
    ///
    /// with E looking back one cell and H looking ahead. The difference is
    /// taken from here towards that neighbour, `hop` away, which already
    /// carries the sign, so both fields use the same lines.
    @inline(__always)
    private static func correctRun(
        _ count: Int, _ step: Step,
        targetQ: UnsafeMutablePointer<Double>, targetR: UnsafeMutablePointer<Double>,
        sourceQ: UnsafeMutablePointer<Double>, sourceR: UnsafeMutablePointer<Double>,
        coefficientQ: UnsafeMutablePointer<Double>, coefficientR: UnsafeMutablePointer<Double>,
        hop: Int, memory: UnsafeMutablePointer<Double>
    ) {
        let decay = step.decay, gain = step.gain
        var at = 0, slot = 0
        for _ in 0..<count {
            let first = decay * memory[slot] + gain * (sourceR[at + hop] - sourceR[at])
            let second = decay * memory[slot + 1] + gain * (sourceQ[at + hop] - sourceQ[at])
            memory[slot] = first
            memory[slot + 1] = second
            targetQ[at] += coefficientQ[at] * first
            targetR[at] -= coefficientR[at] * second
            at += 3
            slot += 2
        }
    }
}
