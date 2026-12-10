// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import GameController
import UIKit

/// First-launch guide: a short welcome, controllers and what to know before the first game.
/// Adding games happens in the Library, not here.
struct EspressUOnboardingView: View {
    var onFinished: () -> Void

    @StateObject private var input = ControllerMenuInput()
    @Environment(\.scenePhase) private var scenePhase

    @State private var page = 0
    @State private var focus: String?
    @State private var appeared: Set<Int> = []

    private let pageCount = 3
    private var isLastPage: Bool { page == pageCount - 1 }

    var body: some View {
        // The bottom bar sits in a plain VStack under the pages instead of a safe area inset, so its place
        // never depends on how the paged TabView measured the safe area while the cover was appearing.
        VStack(spacing: 0) {
            TabView(selection: $page) {
                welcomePage.tag(0)
                controllerPage.tag(1)
                beforeYouPlayPage.tag(2)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            bottomBar
        }
        .background(EspressUBackground())
        .onAppear {
            input.onCommand = handle
            input.isExclusive = true
            input.start()
            focus = defaultFocus(for: page)
            reveal(page)
        }
        .onDisappear { input.stop() }
        .onValueChange(of: page) {
            focus = defaultFocus(for: $0)
            reveal($0)
        }
        .onValueChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            input.resume()
        }
    }

    // MARK: Pages

    private var welcomePage: some View {
        OnboardingPage(alignment: .center) {
            EspressULogo(side: 116)
                .shadow(color: .black.opacity(0.18), radius: 22, y: 12)
                .scaleEffect(shown(0) ? 1 : 0.8)
                .opacity(shown(0) ? 1 : 0)
                .accessibilityHidden(true)
            VStack(alignment: .center, spacing: 12) {
                Text("Welcome to EspressU")
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(locf("Play your own decrypted games and homebrew on your %@.", UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .offset(y: shown(0) ? 0 : 14)
            .opacity(shown(0) ? 1 : 0)
            .animation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.12), value: appeared)
            Text("EspressU doesn't include any games. Add your own from the Library afterwards.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .opacity(shown(0) ? 1 : 0)
                .animation(.easeOut(duration: 0.5).delay(0.25), value: appeared)
        }
    }

    private var controllerPage: some View {
        OnboardingPage {
            heroTile("gamecontroller.fill", page: 1)
            VStack(alignment: .leading, spacing: 12) {
                Text(loc("Play with a controller"))
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(loc("Pair it in Settings › Bluetooth. Xbox, PlayStation, Switch Pro and MFi controllers work, in games and in every menu of EspressU."))
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .slideIn(shown(1))

            controllerCard
                .slideIn(shown(1), delay: 0.2)

            Text("No controller? The touch controls show up on screen and hide as soon as a controller connects.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .slideIn(shown(1), delay: 0.28)
        }
    }

    private var controllerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if input.controllers.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: "gamecontroller")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("No controller yet. It shows up here as soon as it's paired.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            } else {
                ForEach(Array(input.controllers.enumerated()), id: \.offset) { _, controller in
                    HStack(spacing: 14) {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 26))
                            .foregroundColor(EspressUTheme.accentText)
                            .symbolEffect(.bounce, value: input.controllers.count)
                            .accessibilityHidden(true)
                        Text(loc(controller.vendorName ?? "Controller"))
                            .font(.headline)
                        Spacer(minLength: 0)
                        Text("Ready")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(Color(light: "#17663F", dark: "#7FE0AE"))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(light: "#DDF3E7", dark: "#173A2A"), in: Capsule())
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .espressUSurface(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(.default, value: input.controllers.count)
    }

    /// Hero tile shared by the pages without the app logo.
    private func heroTile(_ symbol: String, page index: Int) -> some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(EspressUTheme.pixelBlue.opacity(0.14))
            .frame(width: 84, height: 84)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundColor(EspressUTheme.accentText)
            )
            .scaleEffect(shown(index) ? 1 : 0.8)
            .opacity(shown(index) ? 1 : 0)
            .animation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.05), value: appeared)
            .accessibilityHidden(true)
    }

    private func shown(_ index: Int) -> Bool { appeared.contains(index) }

    private func reveal(_ index: Int) {
        withAnimation(.spring(response: 0.7, dampingFraction: 0.8).delay(0.1)) { _ = appeared.insert(index) }
    }

    private var beforeYouPlayPage: some View {
        OnboardingPage {
            heroTile("square.and.arrow.down.fill", page: 2)
            VStack(alignment: .leading, spacing: 12) {
                Text("Before you play")
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text("EspressU runs games on the CPU interpreter. Performance depends on the game and your device, and some games will run slowly.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .slideIn(shown(2))

            VStack(alignment: .leading, spacing: 14) {
                step(1, loc("Add your games"), loc("Use Add in the Library. A single .wua file is easiest, decrypted game folders and .rpx files work too."))
                step(2, loc("Decrypted games only"), loc("Encrypted dumps will not load. EspressU does not decrypt anything."))
                step(3, loc("Free up memory"), loc("Close other apps first. Long sessions get warm."))
            }
            .slideIn(shown(2), delay: 0.2)
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .monospacedDigit()
                .foregroundColor(EspressUTheme.accentText)
                .frame(width: 28, height: 28)
                .background(Circle().fill(EspressUTheme.pixelBlue.opacity(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).padding(.top, 3)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(locf("Step %@: %@. %@", number, title, detail))
    }

    // MARK: Bottom bar

    private var primaryTitle: String {
        switch page {
        case 0: return loc("Get started")
        case pageCount - 1: return loc("Start playing")
        default: return loc("Next")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Capsule()
                        .fill(index == page ? EspressUTheme.pixelBlue : Color(UIColor.tertiaryLabel))
                        .frame(width: index == page ? 20 : 7, height: 7)
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: page)
            .padding(.bottom, 4)
            .accessibilityHidden(true)

            // Solid capsule: the interactive glass style could render greyed out and
            // swallow taps while the cover was still settling on first launch.
            Button(action: advance) {
                Text(primaryTitle)
                    .font(EspressUTheme.Font.primaryButton)
                    .foregroundColor(EspressUTheme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(EspressUTheme.pixelBlue, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .controllerFocusRing(isFocused("next"), shape: Capsule())
            .accessibilityHint(isLastPage ? loc("Finishes the guide and opens your library.") : loc("Goes to the next page."))

            Button(action: goBack) {
                Text("Back")
                    .font(.body)
                    .foregroundColor(EspressUTheme.accentText)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .controllerFocusRing(isFocused("back"), shape: Capsule())
            .opacity(page == 0 ? 0 : 1)
            .disabled(page == 0)
            .accessibilityHidden(page == 0)

            if input.showsFocus {
                HStack(spacing: 16) {
                    ControllerButtonHint(symbol: input.confirmSymbol, text: loc("Select"))
                    if page > 0 { ControllerButtonHint(symbol: input.backSymbol, text: loc("Back")) }
                }
            }
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    // MARK: Navigation and controller

    private func isFocused(_ id: String) -> Bool {
        input.showsFocus && focus == id
    }

    private var focusGrid: ControllerFocusGrid {
        switch page {
        case 0: return ControllerFocusGrid(rows: [["next"]])
        default: return ControllerFocusGrid(rows: [["next"], ["back"]])
        }
    }

    private func defaultFocus(for page: Int) -> String { "next" }

    private func handle(_ command: ControllerMenuCommand) {
        switch command {
        case .up, .down, .left, .right:
            focus = focusGrid.move(focus, command)
        case .confirm:
            activate(focus ?? defaultFocus(for: page))
        case .back, .previousPage:
            if page > 0 { goBack() }
        case .nextPage:
            if !isLastPage { advance() }
        case .menu:
            advance()
        case .alternate, .select:
            break
        }
    }

    private func activate(_ id: String) {
        switch id {
        case "next": advance()
        case "back": goBack()
        default: break
        }
    }

    private func advance() {
        if isLastPage { finish() } else { withAnimation { page += 1 } }
    }

    private func goBack() {
        withAnimation { page = max(0, page - 1) }
    }

    private func finish() {
        input.stop()
        OnboardingState.markCompleted()
        onFinished()
    }
}

/// One page of the guide: left-aligned, readable width, centred vertically when it fits and scrolling when it doesn't.
private struct OnboardingPage<Content: View>: View {
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: alignment, spacing: 28) {
                    content
                }
                .frame(maxWidth: 520, alignment: alignment == .center ? .center : .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private extension View {
    /// Slides up 14pt and fades in once its page is current.
    func slideIn(_ shown: Bool, delay: Double = 0.12) -> some View {
        self
            .offset(y: shown ? 0 : 14)
            .opacity(shown ? 1 : 0)
            .animation(.spring(response: 0.7, dampingFraction: 0.8).delay(delay), value: shown)
    }
}
