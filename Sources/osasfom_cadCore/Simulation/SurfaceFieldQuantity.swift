import Foundation

/// Which quantity a surface-field map shows.
///
/// The three are read for different reasons and none substitutes for another.
/// E normal to a conductor is its charge distribution and is what breaks
/// down; tangential H is what the metal carries; surface current is where the
/// structure is actually working — a patch's current maximum is at the centre
/// while its E maximum is at the radiating edges, half a wavelength away.
public enum SurfaceFieldQuantity: String, Codable, CaseIterable, Identifiable, Sendable {
    /// |E| on the surface, V/m.
    case electricField
    /// |H| on the surface, A/m.
    case magneticField
    /// |J_s| = |n̂ × ΔH|, the surface current density, A/m.
    case surfaceCurrent

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .electricField: return "E-field"
        case .magneticField: return "H-field"
        case .surfaceCurrent: return "Surface current"
        }
    }

    /// SI unit of the raw magnitude. Surface current density is per metre of
    /// width, so amps per metre — the same unit as H, which is exactly what
    /// the boundary condition n̂ × ΔH = J_s says.
    public var unitLabel: String {
        switch self {
        case .electricField: return "V/m"
        case .magneticField, .surfaceCurrent: return "A/m"
        }
    }

    public var symbolName: String {
        switch self {
        case .electricField: return "bolt"
        case .magneticField: return "magnet"
        case .surfaceCurrent: return "arrow.triangle.swap"
        }
    }
}
