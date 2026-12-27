import AppKit
import osasfom_cadCore

extension NSColor {
    convenience init(_ color: RGBAColor) {
        self.init(
            srgbRed: CGFloat(color.red),
            green: CGFloat(color.green),
            blue: CGFloat(color.blue),
            alpha: CGFloat(color.alpha)
        )
    }
}

/// Viewport palette, in one place so the scene reads as a single design.
///
/// One for each appearance rather than dynamic system colours: SceneKit holds
/// on to whatever a colour came out as when the material was made, and draws
/// from a thread that has no appearance of its own. The scene is told which
/// palette to use and rebuilt from it when that changes.
public struct SceneStyle: Equatable {
    public let background: NSColor
    /// The outline of a selected body.
    public let selection: NSColor
    /// Added to the light a selected body reflects.
    public let selectionGlow: NSColor
    /// What a selected body's own colour is blended toward, and how far.
    public let selectionTint: RGBAColor
    public let selectionTintAmount: Double
    public let grid: NSColor
    public let gridMajor: NSColor
    public let axisX: NSColor
    public let axisY: NSColor
    public let axisZ: NSColor
    public let domain: NSColor
    /// The Yee grid. A cool steel blue, deliberately unlike the teal domain
    /// box it sits inside and the neutral grey reference grid it crosses —
    /// three sets of lines in one viewport need to stay tellable apart.
    public let simulationMesh: NSColor
    public let port: NSColor
    /// A lumped port's first terminal (`begin`) — voltage is measured from
    /// here toward `end`, so begin/end get visually distinct colors.
    public let portBegin: NSColor
    public let portEnd: NSColor

    public static let dark = SceneStyle(
        background: NSColor(calibratedWhite: 0.08, alpha: 1),
        selection: .systemYellow.resolved(for: .darkAqua),
        selectionGlow: .systemYellow.resolved(for: .darkAqua).withAlphaComponent(0.30),
        selectionTint: .neutralGray,
        selectionTintAmount: 0,
        grid: NSColor(calibratedWhite: 0.30, alpha: 1),
        gridMajor: NSColor(calibratedWhite: 0.42, alpha: 1),
        axisX: .systemRed.resolved(for: .darkAqua),
        axisY: .systemGreen.resolved(for: .darkAqua),
        axisZ: .systemBlue.resolved(for: .darkAqua),
        domain: .systemTeal.resolved(for: .darkAqua),
        simulationMesh: NSColor(calibratedRed: 0.45, green: 0.66, blue: 0.85, alpha: 1),
        port: .systemPink.resolved(for: .darkAqua),
        portBegin: .systemRed.resolved(for: .darkAqua),
        portEnd: .systemBlue.resolved(for: .darkAqua)
    )

    /// Lines are darker than their system colours: those are tuned for filled
    /// shapes, and a one-pixel line in them all but vanishes on a pale
    /// background. Selection is mostly a tint here and only a faint glow for
    /// a similar reason: light added to a pale metal bleaches it.
    public static let light = SceneStyle(
        background: NSColor(calibratedWhite: 0.95, alpha: 1),
        selection: .line(0.80, 0.42, 0.00),
        selectionGlow: NSColor(srgbRed: 0.42, green: 0.28, blue: 0.00, alpha: 1),
        selectionTint: RGBAColor(red: 1.00, green: 0.70, blue: 0.08),
        selectionTintAmount: 0.8,
        grid: .line(0.80, 0.80, 0.80),
        gridMajor: .line(0.62, 0.62, 0.62),
        axisX: .line(0.84, 0.13, 0.10),
        axisY: .line(0.08, 0.55, 0.20),
        axisZ: .line(0.05, 0.38, 0.88),
        domain: .line(0.00, 0.45, 0.50),
        simulationMesh: .line(0.16, 0.36, 0.60),
        port: .line(0.86, 0.10, 0.32),
        portBegin: .line(0.84, 0.13, 0.10),
        portEnd: .line(0.05, 0.38, 0.88)
    )

    func selected(_ color: RGBAColor) -> RGBAColor {
        func blend(_ own: Double, _ tint: Double) -> Double {
            own + (tint - own) * selectionTintAmount
        }
        return RGBAColor(
            red: blend(color.red, selectionTint.red),
            green: blend(color.green, selectionTint.green),
            blue: blend(color.blue, selectionTint.blue),
            alpha: color.alpha
        )
    }
}

private extension NSColor {
    /// The colour to give a line for it to be seen as this one.
    ///
    /// A line's material emits its colour on top of reflecting it, so it is
    /// drawn with twice the light. On the dark background that only makes it
    /// brighter; on a light one it washes the line out.
    static func line(_ red: Double, _ green: Double, _ blue: Double) -> NSColor {
        func halved(_ component: Double) -> CGFloat {
            let light = component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
            let half = light / 2
            return half <= 0.0031308 ? half * 12.92 : 1.055 * pow(half, 1 / 2.4) - 0.055
        }
        return NSColor(srgbRed: halved(red), green: halved(green), blue: halved(blue), alpha: 1)
    }

    /// The fixed colour a system colour stands for in one appearance.
    func resolved(for name: NSAppearance.Name) -> NSColor {
        var color = self
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            color = usingColorSpace(.sRGB) ?? self
        }
        return color
    }
}
