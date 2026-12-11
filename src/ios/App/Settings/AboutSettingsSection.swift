import SwiftUI

private extension Bundle {
    var appVersionString: String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}

struct AboutSettingsSection: View {
    @State private var showingResetConfirmation = false
    @State private var resetMessage: String?

    var body: some View {
        // App header, the way About pages in iOS start: icon, name and version, centred and without a card.
        Section {
            VStack(spacing: 10) {
                EspressULogo(side: 84)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    .accessibilityHidden(true)
                Text(verbatim: "EspressU")
                    .font(.title2.weight(.bold))
                    .foregroundColor(EspressUTheme.brownDarkest)
                Text(locf("Version %@", Bundle.main.appVersionString))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundColor(EspressUTheme.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
            .accessibilityElement(children: .combine)
        }

        Section {
            SettingsRow(label: loc("Created by"), value: loc("Amar"), icon: "person.fill")
            Link(destination: URL(string: "https://github.com/EspressU/EspressU-Emu")!) {
                Label("View on GitHub", systemImage: "arrow.up.right.square")
                    .font(.subheadline.weight(.semibold))
            }
            Link(destination: URL(string: "https://discord.gg/espressu")!) {
                Label("Join the Discord", systemImage: "bubble.left.and.bubble.right")
                    .font(.subheadline.weight(.semibold))
            }
            NavigationLink {
                OpenSourceLicencesView()
            } label: {
                Label("Open-source licences", systemImage: "doc.text")
                    .font(.subheadline.weight(.semibold))
            }
            SettingsOnboardingRow(onRequestReopen: {
                NotificationCenter.default.post(name: .espressuReopenOnboarding, object: nil)
            })
        } header: {
            SettingsSectionHeader(loc("About"), icon: "info.circle", accent: .system)
        } footer: {
            Text("EspressU is built on Cemu and based on [MuffinEMU](https://github.com/MuffinEMU/Muffin-EMU) by Void.")
                .font(.footnote)
                .foregroundColor(EspressUTheme.secondaryText)
        }
        .foregroundColor(EspressUTheme.brownDarkest)

        // The one destructive action gets its own group at the end, as in the iOS Settings app.
        Section {
            Button(role: .destructive) {
                showingResetConfirmation = true
            } label: {
                DestructiveSettingsLabel(title: loc("Reset settings to defaults"), systemImage: "arrow.counterclockwise")
            }
        } footer: {
            if let resetMessage {
                Text(loc(resetMessage))
                    .font(.footnote)
                    .foregroundColor(EspressUTheme.secondaryText)
            }
        }
        .confirmationDialog("Reset settings to defaults?", isPresented: $showingResetConfirmation, titleVisibility: .visible) {
            Button("Reset Settings", role: .destructive) {
                SettingsDefaults.reset(includingPerGameOverrides: false)
                resetMessage = loc("Settings reset to defaults.")
                NotificationCenter.default.post(name: .espressuReopenOnboarding, object: nil)
            }
            Button("Reset Settings and Per-Game Options", role: .destructive) {
                SettingsDefaults.reset(includingPerGameOverrides: true)
                resetMessage = loc("Settings and per-game options reset to defaults.")
                NotificationCenter.default.post(name: .espressuReopenOnboarding, object: nil)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Puts every option in Settings back to its default, including controls, graphics, audio, overlay, appearance and Built-in JIT with its pairing file, and shows the welcome guide again. Your library, favourites, keys.txt, accounts and theme are not affected. Per-game options stay unless you pick the second button.")
        }
    }
}
