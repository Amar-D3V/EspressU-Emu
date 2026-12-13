// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

import UIKit
import ObjectiveC
import Combine

/// Home Screen quick actions: touching and holding the app icon offers the games played last, and picking one
/// starts it.
final class QuickActions: ObservableObject {
    static let shared = QuickActions()
    static let playType = "espressu.play"
    private static let gameIDKey = "gameID"
    private static let maximumGames = 3

    /// A game a quick action asked for that the library has not started yet.
    @Published var requestedGameID: String?
    private var requestedAt = Date.distantPast

    /// The request, unless it is so old that starting the game now would surprise the player (for example after
    /// they finished the game that was running when they used the quick action).
    var freshRequest: String? {
        guard let requestedGameID, Date().timeIntervalSince(requestedAt) < 60 else { return nil }
        return requestedGameID
    }

    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == Self.playType, let id = item.userInfo?[Self.gameIDKey] as? String else { return false }
        request(gameID: id)
        return true
    }

    /// Asks the library to start a game (from a quick action, Siri or the Shortcuts app).
    func request(gameID id: String) {
        DispatchQueue.main.async {
            self.requestedAt = Date()
            self.requestedGameID = id
        }
    }

    /// Offers the games played last, newest first. Games on a drive that is not connected are left out.
    static func update(games: [GameMetadata]) {
        let stats = LibraryPlayStats.shared
        let recent = games
            .compactMap { game in stats.entry(for: game.id).map { (game, $0.last) } }
            .filter { !$0.0.isUnavailable }
            .sorted { $0.1 > $1.1 }
            .prefix(maximumGames)
        let items = recent.map { game, _ in
            UIApplicationShortcutItem(type: playType,
                                      localizedTitle: game.cardName.name,
                                      localizedSubtitle: loc("Play"),
                                      icon: UIApplicationShortcutIcon(systemImageName: "play.fill"),
                                      userInfo: [gameIDKey: game.id as NSString])
        }
        DispatchQueue.main.async {
            UIApplication.shared.shortcutItems = items
            GameLibrarySnapshot.update(games)
        }
    }
}

extension QuickActions {
    private static var listening = false

    /// SwiftUI's scene delegate receives quick actions but passes nothing on, and giving the scene a delegate of our
    /// own (or answering the scene configuration call) makes it recurse at launch on iOS 27. So its two entry points
    /// get wrapped in place: the existing methods keep running, then the item goes to `handle`. No method is added,
    /// so what the delegate responds to stays the same. If SwiftUI renames the class, quick actions just open the app.
    static func listenOnSwiftUISceneDelegate() {
        guard !listening, let cls = NSClassFromString("_TtC7SwiftUI16AppSceneDelegate") else { return }
        listening = true

        let connect = #selector(UISceneDelegate.scene(_:willConnectTo:options:))
        if let method = class_getInstanceMethod(cls, connect) {
            typealias Fn = @convention(c) (AnyObject, Selector, UIScene, UISceneSession, UIScene.ConnectionOptions) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
            let block: @convention(block) (AnyObject, UIScene, UISceneSession, UIScene.ConnectionOptions) -> Void = {
                me, scene, session, options in
                original(me, connect, scene, session, options)
                if let item = options.shortcutItem { shared.handle(item) }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }

        let perform = #selector(UIWindowSceneDelegate.windowScene(_:performActionFor:completionHandler:))
        if let method = class_getInstanceMethod(cls, perform) {
            typealias Fn = @convention(c) (AnyObject, Selector, UIWindowScene, UIApplicationShortcutItem,
                                           @escaping @convention(block) (Bool) -> Void) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Fn.self)
            let block: @convention(block) (AnyObject, UIWindowScene, UIApplicationShortcutItem,
                                           @escaping @convention(block) (Bool) -> Void) -> Void = {
                me, scene, item, done in
                if shared.handle(item) { done(true) } else { original(me, perform, scene, item, done) }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
