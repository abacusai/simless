// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation
import UIKit
import ObjectiveC

/// A tap on an alert's button (UIAlertController, and so SwiftUI's .alert and .confirmationDialog when UIKit draws them) runs
/// that button's action directly, as UIKit does when a person taps it: the action's handler, then the alert goes away. A
/// disabled action does nothing, as on a device. A synthesized touch on the action view relies on a gesture recognizer that
/// often does not fire in a window with no scene, so the alert stayed up and its action never ran.
enum AlertActions {
    /// The action of the alert button `view` is in (or is), with the controller that shows it; nil for any other view.
    static func action(of view: UIView?) -> (UIAlertAction, UIAlertController)? {
        var v = view
        var action: UIAlertAction?
        while let cur = v {
            if action == nil, String(describing: type(of: cur)).contains("AlertControllerActionView"),
               cur.responds(to: NSSelectorFromString("action")) {
                action = cur.value(forKey: "action") as? UIAlertAction
            }
            if let action {
                var r: UIResponder? = cur
                while let next = r {
                    if let controller = next as? UIAlertController, controller.actions.contains(where: { $0 === action }) { return (action, controller) }
                    r = next.next
                }
            }
            v = cur.superview
        }
        return nil
    }

    /// Runs the action of the alert button under `view`; nil when `view` is no alert button, or when its handler can't be read
    /// (the caller then falls back to a plain touch). "alert action" when it ran, "alert action disabled" when the action is
    /// disabled (nothing happens, as on a device).
    static func press(_ view: UIView?) -> String? {
        guard let (action, controller) = action(of: view) else { return nil }
        guard action.isEnabled else { return "alert action disabled" }
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        // `handler` is private: read it only if the selector exists, and only if it is a block.
        guard action.responds(to: NSSelectorFromString("handler")) else { return nil }
        let object = action.value(forKey: "handler") as AnyObject?
        if let object, !String(describing: type(of: object)).contains("Block") { return nil }
        let handler = object.map { unsafeBitCast($0, to: Handler.self) }
        // UIKit's order for a tapped button: the alert is dismissed first, then the handler runs in the dismissal completion
        // (SwiftUI's handler runs the button's action and closes its presentation). An action with no handler just closes.
        var ran = false
        if let presenter = controller.presentingViewController {
            presenter.dismiss(animated: false) {
                handler?(action)
                ran = true
            }
        } else {
            handler?(action)
            ran = true
        }
        let end = Date().addingTimeInterval(1)
        while !ran && Date() < end { Input.spin(0.02) }
        Input.spin(0.05)
        return handler == nil ? "alert closed (its action has no handler)" : "alert action"
    }
}
