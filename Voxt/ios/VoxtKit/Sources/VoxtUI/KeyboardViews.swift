import SwiftUI
import VoxtDesign
import VoxtKit
#if os(iOS)
import UIKit
#endif

/// Above every tab while the keyboard's session is on: the app holds the
/// microphone for the keyboard in every app.
struct KeyboardBanner: View {
    @ObservedObject var host: DictationHost
    var language = ""
    var onTurnOff: () -> Void = {}

    var body: some View {
        if host.active {
            VoxtLiveStrip(
                label: L("Voxt keyboard is ready"),
                actionTitle: L("Turn off"),
                actionIdentifier: "keyboard.turnOff",
                onAction: onTurnOff
            )
        }
    }
}

/// How to turn the Voxt keyboard on, and what it does.
struct KeyboardSettings: View {
    @ObservedObject var model: AppModel
    @Environment(\.voxtTheme) private var theme

    var body: some View {
        Form {
            Section {
                Text(L("Speak in any app: the Voxt keyboard types what you say, cleaned up or translated by your language model, like the Voice screen."))
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textPrimary.color)
                Text(L("1. In Settings → General → Keyboard → Keyboards, add Voxt and allow Full Access (the keyboard reaches this app through it; it sends nothing elsewhere)."))
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                Text(L("2. Open Voxt once. It keeps the microphone ready in the background (the microphone indicator shows), so the keyboard then works in any app without coming back here."))
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
                Text(L("3. Turn off ends it. If iOS closes Voxt (a restart, or you close it), open Voxt once again."))
                    .voxtText(.callout)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }
            Section {
                Toggle(L("Ready when Voxt opens"), isOn: $model.settings.keyboard.ready)
                    .voxtText(.body)
                    .accessibilityIdentifier("keyboard.ready")
            } footer: {
                Text(L("Off: the keyboard turns the microphone on when you first tap it, by opening Voxt."))
                    .voxtText(.footnote)
                    .foregroundStyle(theme.colors.textSecondary.color)
            }
            #if os(iOS)
            Section {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    HStack {
                        Text(L("Open Settings"))
                            .voxtText(.body)
                            .foregroundStyle(theme.colors.textPrimary.color)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.colors.textSecondary.color)
                    }
                }
            }
            #endif
        }
        .voxtGroupedSurface()
        .navigationTitle(L("Voxt keyboard"))
        .inlineTitle()
    }
}
