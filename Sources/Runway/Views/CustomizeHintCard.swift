import SwiftUI

/// One-time first-run hint card shown while `OnboardingStore.isCustomizeHintPending` is set by
/// `FirstRunSeeder`. Dismissed only via its close button (visiting Customize leaves it visible).
struct CustomizeHintCard: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout

    var body: some View {
        DismissableHintCard(
            systemImage: "slider.horizontal.3",
            title: "Welcome to Runway",
            message: "Enabled the AI tools found on your Mac. Add or hide providers anytime.",
            buttonTitle: "Open Customize",
            action: { withAnimation(Motion.modeSwitch) { layout.screen = .customize } },
            onDismiss: { withAnimation(Motion.spring) { container.onboarding.dismissCustomizeHint() } }
        )
    }
}
