import SwiftUI

/// How the popover tray and grouped cards paint their base (`PopoverSurface` and `CardSurfaceModifier`).
/// Defaults to `.opaque` so windowless hosts like `ShareCardView` render solidly.
enum PopoverSurfaceTreatment: Equatable, Sendable {
    /// Solid panel: opaque tray and opaque card base.
    case opaque
    /// Clear page revealing behind-window vibrancy; cards use `.regularMaterial` for legibility.
    case translucent
}

private struct PopoverSurfaceTreatmentKey: EnvironmentKey {
    static let defaultValue: PopoverSurfaceTreatment = .opaque
}

extension EnvironmentValues {
    var popoverSurfaceTreatment: PopoverSurfaceTreatment {
        get { self[PopoverSurfaceTreatmentKey.self] }
        set { self[PopoverSurfaceTreatmentKey.self] = newValue }
    }
}
