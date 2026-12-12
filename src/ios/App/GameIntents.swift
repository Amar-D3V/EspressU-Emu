// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

import AppIntents
import Foundation

/// A game in the library, as Siri, Spotlight and the Shortcuts app see it. The library is scanned at launch, so
/// the names come from a small snapshot the app keeps whenever its game list changes.
struct GameEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Game")
    static var defaultQuery = GameEntityQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct GameEntityQuery: EntityStringQuery {
    func entities(for identifiers: [GameEntity.ID]) async throws -> [GameEntity] {
        let all = GameLibrarySnapshot.games
        return identifiers.compactMap { id in all.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [GameEntity] {
        GameLibrarySnapshot.games.filter {
            $0.name.range(of: string, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    func suggestedEntities() async throws -> [GameEntity] {
        GameLibrarySnapshot.games
    }
}

/// The names Siri and Shortcuts offer, the games played last first.
enum GameLibrarySnapshot {
    private static let key = "espressu.intents.library"

    static var games: [GameEntity] {
        let stored = UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? []
        return stored.compactMap { entry in
            guard let id = entry["id"], let name = entry["name"] else { return nil }
            return GameEntity(id: id, name: name)
        }
    }

    static func update(_ games: [GameMetadata]) {
        let stats = LibraryPlayStats.shared
        let ordered = games.filter { !$0.isUnavailable }.sorted { lhs, rhs in
            switch (stats.entry(for: lhs.id)?.last, stats.entry(for: rhs.id)?.last) {
            case let (l?, r?): return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.sortTitle.localizedCaseInsensitiveCompare(rhs.sortTitle) == .orderedAscending
            }
        }
        let entries = ordered.map { ["id": $0.id, "name": $0.cardName.name] }
        guard entries != (UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? []) else { return }
        UserDefaults.standard.set(entries, forKey: key)
        if #available(iOS 17.4, *) {
            EspressUShortcuts.updateAppShortcutParameters()
        }
    }
}

struct PlayGameIntent: AppIntent {
    static var title: LocalizedStringResource = "Play Game"
    static var description = IntentDescription("Opens EspressU and starts a game from your library.")
    static var openAppWhenRun = true

    @Parameter(title: "Game")
    var game: GameEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickActions.shared.request(gameID: game.id)
        return .result()
    }
}

struct ContinuePlayingIntent: AppIntent {
    static var title: LocalizedStringResource = "Continue Playing"
    static var description = IntentDescription("Opens EspressU and starts the game you played last.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        if let last = GameLibrarySnapshot.games.first {
            QuickActions.shared.request(gameID: last.id)
        }
        return .result()
    }
}

struct EspressUShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayGameIntent(),
                    phrases: ["Play \(\.$game) in \(.applicationName)",
                              "Start \(\.$game) in \(.applicationName)",
                              "Play \(\.$game) with \(.applicationName)"],
                    shortTitle: "Play Game",
                    systemImageName: "play.fill")
        AppShortcut(intent: ContinuePlayingIntent(),
                    phrases: ["Continue playing in \(.applicationName)",
                              "Resume my game in \(.applicationName)"],
                    shortTitle: "Continue Playing",
                    systemImageName: "arrow.clockwise")
    }
}
