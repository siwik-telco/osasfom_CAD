import osasfom_cadCore

/// SwiftUI declares its own `Axis` (horizontal/vertical). A module-scope alias
/// resolves unqualified uses in this target to the geometric axis, so the views
/// do not have to spell out `osasfom_cadCore.Axis` everywhere.
typealias Axis = osasfom_cadCore.Axis

/// Foundation gained its own `Expression` in the macOS 15 SDK, which makes the
/// unqualified name ambiguous here. Same cure: in this target it always means
/// the model's parametric expression.
typealias Expression = osasfom_cadCore.Expression
