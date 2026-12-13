// Copyright (c) 2026 MuffinEMU Development Team.
// SPDX-License-Identifier: MPL-2.0
// This notice must be kept in any copy or derivative (MPL-2.0 §3.4).

import SwiftUI
import UIKit

enum OrientationPolicy {
    private static var inGame = false

    private static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    static var mask: UIInterfaceOrientationMask {
        guard isPhone else { return .landscape }
        return inGame ? .landscape : .allButUpsideDown
    }

    static func setInGame(_ value: Bool) {
        guard inGame != value else { return }
        inGame = value
        apply()
    }

    static func apply() {
        guard isPhone else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            let target: UIInterfaceOrientationMask = inGame ? .landscape : .portrait
            if #available(iOS 16.0, *) {
                scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                if inGame ? scene.interfaceOrientation.isPortrait : scene.interfaceOrientation.isLandscape {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
                }
            } else if inGame ? scene.interfaceOrientation.isPortrait : scene.interfaceOrientation.isLandscape {
                let value: UIInterfaceOrientation = inGame ? .landscapeRight : .portrait
                UIDevice.current.setValue(value.rawValue, forKey: "orientation")
            }
        }
        if #unavailable(iOS 16.0) {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationPolicy.mask
    }

    // Home Screen quick actions. No scene delegate of our own: giving the window scene a delegate class makes SwiftUI's
    // own scene delegate recurse at launch (iOS 27). A cold launch hands the item over in the connection options here;
    // the configuration goes back unchanged, so SwiftUI keeps setting up the scene itself.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem {
            QuickActions.shared.handle(item)
        }
        return connectingSceneSession.configuration
    }

    // A quick action while the app is already running; SwiftUI's scene delegate passes it on to the app delegate.
    func application(_ application: UIApplication, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickActions.shared.handle(shortcutItem))
    }
}
