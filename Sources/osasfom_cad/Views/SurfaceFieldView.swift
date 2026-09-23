import SwiftUI
import osasfom_cadCore
import osasfom_cadSolver

/// The surface-field results panel: what is painted on the model, at which
/// frequency, and on what scale.
///
/// Every control here feeds the same `FieldScaling` the 3D map and its legend
/// are drawn from, so the numbers in this panel and the colours in the
/// viewport can never describe different things.
struct SurfaceFieldView: View {
    let maps: [SurfaceFieldMap]
    @Binding var frequencyIndex: Int
    @Binding var quantity: SurfaceFieldQuantity
    @Binding var scaling: FieldScaling

    /// The drive level typed into the power field, kept as text so a
    /// half-typed number does not momentarily rescale the whole map.
    @State private var powerText = "1"

    private var map: SurfaceFieldMap? {
        guard !maps.isEmpty else { return nil }
        return maps.indices.contains(frequencyIndex) ? maps[frequencyIndex] : maps[0]
    }

    var body: some View {
        if let map {
            VStack(alignment: .leading, spacing: 12) {
                selectors(map)
                Divider()
                scalingControls(map)
                Divider()
                summary(map)
            }
            .onAppear {
                if let watts = scaling.powerScaling.wattsValue {
                    powerText = String(watts)
                }
            }
        } else {
            empty
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text("No surface fields").font(.headline)
            Text("Enable surface-field recording in Simulation settings and run again. The map is accumulated during the run, so it can't be added to a finished one.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    // MARK: - What is shown

    @ViewBuilder
    private func selectors(_ map: SurfaceFieldMap) -> some View {
        if maps.count > 1 {
            Picker("Frequency", selection: $frequencyIndex) {
                ForEach(maps.indices, id: \.self) { index in
                    Text(FrequencyFormatter.string(hertz: maps[index].hertz)).tag(index)
                }
            }
            .pickerStyle(.segmented)
        }

        Picker("Quantity", selection: $quantity) {
            ForEach(SurfaceFieldQuantity.allCases) { option in
                Text(option.displayName).tag(option)
            }
        }
        .pickerStyle(.segmented)

        Picker("Scale", selection: $scaling.scale) {
            ForEach(FieldScale.allCases) { option in
                Text(option.displayName).tag(option)
            }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - Scaling

    @ViewBuilder
    private func scalingControls(_ map: SurfaceFieldMap) -> some View {
        Text("Scaling").font(.caption.bold()).foregroundStyle(.secondary)

        Picker("Amplitude", selection: $scaling.amplitude) {
            ForEach(FieldAmplitude.allCases) { option in
                Text(option.displayName).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .help("Peak is the phasor amplitude the solver computes. RMS is amplitude ÷ √2 — the convention exposure limits and field meters use.")

        Toggle("Normalize to peak", isOn: $scaling.normalizesToPeak)
            .help("Divide through by the strongest point of this map: shape without level. Turn it off to read absolute values.")

        powerControl(map)
        rangeControl(map)
    }

    /// Restating the fields at a chosen drive level — the one control that
    /// turns an arbitrary-unit distribution into volts per metre.
    @ViewBuilder
    private func powerControl(_ map: SurfaceFieldMap) -> some View {
        Toggle(
            "Scale to input power",
            isOn: Binding(
                get: { scaling.powerScaling.wattsValue != nil },
                set: { isOn in
                    scaling.powerScaling = isOn
                        ? .acceptedPower(watts: Double(powerText) ?? 1)
                        : .asSimulated
                }
            )
        )
        .disabled(map.acceptedPowerWatts == nil)

        if scaling.powerScaling.wattsValue != nil {
            HStack {
                Text("Accepted power").foregroundStyle(.secondary)
                Spacer()
                TextField("", text: $powerText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .onSubmit { commitPower() }
                    .onChange(of: powerText) { _ in commitPower() }
                Text("W").font(.caption).foregroundStyle(.secondary)
            }
        }

        if map.acceptedPowerWatts == nil {
            Label(
                "This run recorded no usable port power, so the fields can't be restated at a drive level. They are in arbitrary units and must not be read as field strengths.",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if scaling.powerScaling.wattsValue == nil {
            Text("Fields are in the solver's arbitrary source units. Switch this on to read them in \(quantity.unitLabel).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func commitPower() {
        guard let watts = Double(powerText), watts > 0 else { return }
        scaling.powerScaling = .acceptedPower(watts: watts)
    }

    /// The span the colour ramp covers. Automatic tracks each map's own peak;
    /// manual is what makes two maps comparable by colour.
    @ViewBuilder
    private func rangeControl(_ map: SurfaceFieldMap) -> some View {
        let mapping = mapping(for: map)
        let isAutomatic = scaling.range.dynamicRangeDbValue != nil

        Picker(
            "Range",
            selection: Binding(
                get: { isAutomatic },
                set: { automatic in
                    let window = mapping.window
                    scaling.range = automatic
                        ? .automatic(dynamicRangeDb: 40)
                        : .manual(minimum: window.minimum, maximum: window.maximum)
                }
            )
        ) {
            Text("Automatic").tag(true)
            Text("Manual").tag(false)
        }
        .pickerStyle(.segmented)

        switch scaling.range {
        case .automatic(let dynamicRangeDb) where scaling.scale == .decibel:
            HStack(spacing: 6) {
                Text("Dynamic range").foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { dynamicRangeDb },
                        set: { scaling.range = .automatic(dynamicRangeDb: $0) }
                    ),
                    in: 5...80,
                    step: 5
                )
                Text("\(Int(dynamicRangeDb)) dB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)
            }
            .help("How far below the peak the colour scale reaches. Everything below the floor is drawn at the bottom colour.")

        case .automatic:
            // A linear map runs from zero to the peak; a dynamic range is a
            // logarithmic idea and there is nothing here for it to do.
            Text("Zero to the peak of this map.")
                .font(.caption)
                .foregroundStyle(.secondary)

        case .manual(let minimum, let maximum):
            HStack {
                Text("Limits").foregroundStyle(.secondary)
                Spacer()
                TextField(
                    "min",
                    value: Binding(
                        get: { minimum },
                        set: { scaling.range = .manual(minimum: $0, maximum: maximum) }
                    ),
                    format: FieldFormat.scientific
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                TextField(
                    "max",
                    value: Binding(
                        get: { maximum },
                        set: { scaling.range = .manual(minimum: minimum, maximum: $0) }
                    ),
                    format: FieldFormat.scientific
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                Text(mapping.axisLabel).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Summary

    private func summary(_ map: SurfaceFieldMap) -> some View {
        let mapping = mapping(for: map)
        let peak = map.peak(quantity)

        return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            if let peak {
                GridRow {
                    Text("Peak \(quantity.displayName.lowercased())").foregroundStyle(.secondary)
                    Text(peakText(peak.magnitude, mapping: mapping))
                        .monospacedDigit()
                }
                GridRow {
                    Text("Located at").foregroundStyle(.secondary)
                    Text(String(
                        format: "%.1f, %.1f, %.1f mm",
                        peak.position.x * 1000,
                        peak.position.y * 1000,
                        peak.position.z * 1000
                    ))
                    .monospacedDigit()
                }
            }
            if let accepted = map.acceptedPowerWatts {
                GridRow {
                    Text("Recorded at").foregroundStyle(.secondary)
                    Text(String(format: "%.3g W accepted", accepted)).monospacedDigit()
                }
            }
            GridRow {
                Text("Surface").foregroundStyle(.secondary)
                Text("\(map.samples.count.formatted()) cell faces")
            }
        }
        .font(.callout)
    }

    /// The peak as a number with its unit — or, when the run cannot support
    /// an absolute one, marked as the arbitrary figure it is.
    private func peakText(_ magnitude: Double, mapping: FieldMapping) -> String {
        let value = mapping.displayValue(magnitude: magnitude)
        let formatted = mapping.format(value)
        if mapping.isNormalized || !mapping.isPowerScaled {
            return "\(formatted) \(mapping.axisLabel) (relative)"
        }
        return "\(formatted) \(mapping.axisLabel)"
    }

    private func mapping(for map: SurfaceFieldMap) -> FieldMapping {
        scaling.mapping(
            peakMagnitude: map.magnitudes(quantity).max() ?? 0,
            acceptedPowerWatts: map.acceptedPowerWatts,
            unitLabel: quantity.unitLabel
        )
    }
}

// MARK: - Legend

/// The colour scale for a surface-field map.
///
/// Reads its window from the same `FieldMapping` the map was coloured with,
/// and its ramp from `FarFieldColorRamp`, which the 3D surface also uses —
/// the legend cannot drift out of step with what it explains.
struct FieldLegendView: View {
    let mapping: FieldMapping

    private var gradient: Gradient {
        Gradient(
            stops: FarFieldColorRamp.stops.reversed().map { stop in
                Gradient.Stop(color: Color(rgba: stop.color), location: 1 - stop.level)
            }
        )
    }

    /// Five evenly spaced ticks. A dB scale divides evenly by construction; a
    /// linear one is labelled at the same fractions of its span, which is the
    /// honest thing to do when the span itself is arbitrary.
    private var ticks: [Double] {
        let window = mapping.window
        let span = window.maximum - window.minimum
        guard span > 0 else { return [window.maximum] }
        return (0...4).map { window.maximum - span * Double($0) / 4 }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            LinearGradient(gradient: gradient, startPoint: .top, endPoint: .bottom)
                .frame(width: 12)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.secondary.opacity(0.35), lineWidth: 0.5)
                )

            GeometryReader { geometry in
                let window = mapping.window
                let span = max(window.maximum - window.minimum, 1e-12)
                ForEach(Array(ticks.enumerated()), id: \.offset) { _, value in
                    let fraction = (window.maximum - value) / span
                    Text(mapping.format(value))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(
                            x: 22,
                            y: min(max(geometry.size.height * fraction, 6), geometry.size.height - 6)
                        )
                }
            }
            .frame(width: 52)
        }
        .frame(height: 110)
        .overlay(alignment: .bottomLeading) {
            Text(mapping.axisLabel)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .offset(y: 13)
        }
    }
}

/// Memoizes the drawn surface map.
///
/// SwiftUI re-evaluates a view's body on every document change, and the map
/// is built there — tens of thousands of quads, a quarter of a million
/// vertices. Rebuilding it for each keystroke in the inspector is the kind of
/// cost that does not show up in a screenshot and makes the whole app feel
/// broken. A reference type is what lets the body memoize without writing to
/// state it is in the middle of reading.
@MainActor
final class SurfaceFieldMeshCache {
    private var key: Int?
    private var cached: SurfaceFieldMesh?

    func mesh(key: Int, build: () -> SurfaceFieldMesh) -> SurfaceFieldMesh {
        if self.key == key, let cached { return cached }
        let mesh = build()
        self.key = key
        self.cached = mesh
        return mesh
    }
}
