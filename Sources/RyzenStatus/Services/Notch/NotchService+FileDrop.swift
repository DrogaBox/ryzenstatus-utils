// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Files dragged over the island.
extension NotchService {
    func fileDragChanged(_ active: Bool, internalDrag: Bool = false) {
        guard running, !suspended, internalDrag || NotchSupport.routesShelf() else { return }
        // A drag that began in the island counts as a visit even when AppKit
        // last reported an exit while the drag still held the page open.
        let finishedIslandDrag = heldDrag && internalDrag && !active
        heldDrag = active && internalDrag
        if !heldDrag { shelfDragExitWork?.cancel(); shelfDragExitWork = nil }
        if active, !internalDrag, NotchSupport.revealsShelfDrag(), !expanded {
            if NotchSupport.dragHintChanges(shown: dragPlaceholder, peeking: peeking, active: true) {
                mutatePresentation { dragPlaceholder = true; peeking = false }
            }
        } else if !active {
            if NotchSupport.dragHintChanges(shown: dragPlaceholder, peeking: peeking, active: false) {
                mutatePresentation { dragPlaceholder = false }
            }
            inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
            if !inside, !pinned { hover(false, afterIslandDrag: finishedIslandDrag) }
        }
        // The companion in the drop hint watches the file come.
        if active, dragPlaceholder, NotchMascotSupport.isEnabled() {
            NotificationCenter.default.post(name: .notchMascotDragMoved, object: nil)
        }
    }

    /// A tile dragged out of the island's shelf is usually headed for
    /// something the open island covers, such as a browser's tabs. Once it
    /// stays out for the close delay, the island closes for the rest of the
    /// drag, unless it is pinned; coming back in first keeps it open.
    func shelfDragMoved(to point: CGPoint) {
        // AppKit reports every move of the drag, so the cheap checks go first.
        guard heldDrag, expanded, !pinned, windowHost?.containsHover(point) != true,
              !pointerOverChildWindow(point), !keepsWorkingSurface else {
            shelfDragExitWork?.cancel(); shelfDragExitWork = nil
            return
        }
        guard shelfDragExitWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.shelfDragExitWork = nil
            guard self.heldDrag, self.expanded, !self.pinned, !self.keepsWorkingSurface,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) != true,
                  !self.pointerOverChildWindow(NSEvent.mouseLocation) else { return }
            // The drag goes on, and ends, without an island to hold open.
            self.heldDrag = false
            self.collapse()
        }
        shelfDragExitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchSupport.closeDelay(), execute: work)
    }

    func canAcceptFileDrop(_ pasteboard: NSPasteboard) -> Bool {
        // Leave file drags to the open media card as they cross the island's
        // edge. The Files page keeps its own Shelf / Optimize destination.
        acceptsUserInteraction && captureControls == nil && modules.contains(.files)
            && !(directMediaDropWorkspace != nil && pasteboard.types?.contains(.fileURL) == true)
            && AppFeature.shelf.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled)
    }

    func beginFileDrop(_ pasteboard: NSPasteboard) {
        guard canAcceptFileDrop(pasteboard) else { return }
        choosingFileDropDestination = NotchFileToolsService.shared.mediaDropContent(for: pasteboard) != nil
        targetsMediaDrop = false
        open(.files, takeFocus: false)
    }

    @discardableResult
    func updateFileDrop(at point: CGPoint) -> Bool {
        let targeted = choosingFileDropDestination
            && NotchFileToolsSupport.mediaDropArea(in: expandedGeometry, size: surfaceSize).contains(point)
        if targetsMediaDrop != targeted { targetsMediaDrop = targeted }
        return !targeted || NotchFileToolsService.shared.canAcceptMediaDrop
    }

    func endFileDrop() {
        let changed = choosingFileDropDestination
        if changed { choosingFileDropDestination = false }
        if targetsMediaDrop { targetsMediaDrop = false }
        if changed, acceptsUserInteraction { refreshPresentation() }
    }

    func keepFileInteractionOpen(_ active: Bool) {
        fileInteractionActive = active
        hover(false)
    }

    func accept(_ pasteboard: NSPasteboard) -> Bool {
        defer { endFileDrop() }
        guard canAcceptFileDrop(pasteboard) else { return false }
        let optimize = choosingFileDropDestination && targetsMediaDrop
        let accepted = optimize
            ? NotchFileToolsService.shared.openMediaDrop(pasteboard)
            : ShelfService.shared.acceptDrop(pasteboard: pasteboard)
        if accepted {
            heldDrag = false
            dragPlaceholder = false
            if !optimize { NotchFileToolsService.shared.hideMedia() }
            open(.files)
            // A little hop for the file it watched come in, once the island rests again.
            reactMascot(.celebrate, patience: 30)
        }
        return accepted
    }
}
