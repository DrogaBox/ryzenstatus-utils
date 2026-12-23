// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import ApplicationServices
import Foundation

/// Which window of an app has the keyboard, and whether it is an open or save
/// dialog. Asked when a side button goes down and never at any other time, so
/// the feature costs nothing between clicks. Never on the main thread: every
/// answer comes from the app in front.
enum MouseNavigationFocusReader {
    typealias Focus = MouseNavigationSupport.Focus<AXUIElement>
    typealias Panel = MouseNavigationSupport.FilePanel

    /// How long one question may take, and all of them together. A browser is
    /// asked while its click waits; everything else after the click was taken.
    struct Limits {
        let question: TimeInterval
        let total: TimeInterval
        static let holdingClick = Limits(question: 0.03, total: 0.06)
        static let afterClick = Limits(question: 0.25, total: 0.5)
    }

    private enum ReadError: Error { case unavailable }

    /// Read identity only. A sheet may be the focused window itself, or the
    /// top-level element of the focused control inside its parent window. Nil
    /// when the app did not say, which is not the same as an ordinary window.
    static func read(_ pid: pid_t, within limits: Limits) -> Focus? {
        let deadline = ProcessInfo.processInfo.systemUptime + limits.total
        func attribute(_ name: String, of element: AXUIElement) throws -> CFTypeRef? {
            let left = min(limits.question, deadline - ProcessInfo.processInfo.systemUptime)
            guard left > 0, AXUIElementSetMessagingTimeout(element, Float(left)) == .success
            else { throw ReadError.unavailable }
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
            case .success: return value
            case .noValue, .attributeUnsupported: return nil
            default: throw ReadError.unavailable
            }
        }
        func element(_ name: String, of parent: AXUIElement, hostedControl: Bool = false) throws -> AXUIElement? {
            guard let value = try attribute(name, of: parent) else { return nil }
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw ReadError.unavailable }
            let result = value as! AXUIElement
            var owner: pid_t = 0
            guard AXUIElementGetPid(result, &owner) == .success, owner > 0 else { throw ReadError.unavailable }
            // A native panel can host a control from another process. Never
            // query that process or use it to establish the panel's identity.
            if owner != pid && hostedControl { return nil }
            guard owner == pid else { throw ReadError.unavailable }
            return result
        }
        func parentWindow(of sheet: AXUIElement) throws -> AXUIElement? {
            try element(kAXWindowAttribute, of: sheet) ?? element(kAXParentAttribute, of: sheet)
        }
        do {
            let app = AXUIElementCreateApplication(pid)
            guard let window = try element(kAXFocusedWindowAttribute, of: app),
                  var role = try attribute(kAXRoleAttribute, of: window) as? String,
                  role == kAXWindowRole || role == kAXSheetRole else { return nil }
            var target = window
            var identifier = try attribute(kAXIdentifierAttribute, of: window) as? String
            let direct = MouseNavigationSupport.isFilePanel(identifier: identifier)
            if let control = try element(kAXFocusedUIElementAttribute, of: app, hostedControl: direct),
               let top = try element(kAXTopLevelUIElementAttribute, of: control), !CFEqual(top, window) {
                let topRole = try attribute(kAXRoleAttribute, of: top) as? String
                if topRole == kAXSheetRole, let parent = try parentWindow(of: top),
                   CFEqual(parent, window) {
                    target = top
                    role = kAXSheetRole
                    identifier = try attribute(kAXIdentifierAttribute, of: top) as? String
                } else {
                    guard direct, role == kAXSheetRole, topRole == kAXWindowRole,
                          let parent = try parentWindow(of: window), CFEqual(parent, top)
                    else { return nil }
                }
            }
            var id = AXWindowResolver.windowID(for: target)
            guard MouseNavigationSupport.isFilePanel(identifier: identifier) else {
                return Focus(element: target, windowID: id, panel: nil)
            }
            if id == nil, role == kAXSheetRole, let parent = try parentWindow(of: target) {
                id = AXWindowResolver.windowID(for: parent)
            }
            guard let panel = Panel(pid: pid, windowID: id, identifier: identifier, element: target)
            else { return nil }
            return Focus(element: target, windowID: id, panel: panel)
        } catch {
            return nil
        }
    }
}
