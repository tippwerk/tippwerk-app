import Foundation

/// Undo/redo for a keyboard (undo/redo actions): third-party iOS keyboards can't reach the
/// app's undo manager, so we record our own edits and replay their inverse. Only valid while the
/// cursor stays where we left it; call `reset()` when the text changes from outside.
public final class UndoableDocument: TextDocument {
    enum Op: Equatable { case insert(String), delete(String) }

    public let base: TextDocument
    private var groups: [[Op]] = []
    private var redoGroups: [[Op]] = []
    private var groupOpen = false
    public static let maxGroups = 50

    public init(_ base: TextDocument) { self.base = base }

    public var contextBefore: String? { base.contextBefore }
    public var contextAfter: String? { base.contextAfter }
    public var selectedText: String? { base.selectedText }
    public var canUndo: Bool { !groups.isEmpty }
    public var canRedo: Bool { !redoGroups.isEmpty }

    public func insertText(_ text: String) {
        // Typing over a selection replaces it.
        if let sel = base.selectedText, !sel.isEmpty { record(.delete(sel)) }
        base.insertText(text)
        record(.insert(text))
    }

    public func deleteBackward() {
        let sel = base.selectedText
        let removed = sel?.isEmpty == false ? sel : base.contextBefore?.last.map(String.init)
        base.deleteBackward()
        if let removed { record(.delete(removed)) }
    }

    /// The next edit starts a new undo step.
    public func checkpoint() { groupOpen = false }

    public func reset() {
        groups.removeAll()
        redoGroups.removeAll()
        groupOpen = false
    }

    @discardableResult
    public func undo() -> Bool {
        guard let g = groups.popLast() else { return false }
        for op in g.reversed() { apply(inverse: op) }
        redoGroups.append(g)
        groupOpen = false
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let g = redoGroups.popLast() else { return false }
        for op in g { apply(op) }
        groups.append(g)
        groupOpen = false
        return true
    }

    private func record(_ op: Op) {
        if !groupOpen {
            groups.append([])
            if groups.count > Self.maxGroups { groups.removeFirst() }
            groupOpen = true
        }
        redoGroups.removeAll()
        groups[groups.count - 1].append(op)
    }

    private func apply(_ op: Op) {
        switch op {
        case .insert(let s): base.insertText(s)
        case .delete(let s): for _ in s { base.deleteBackward() }
        }
    }

    private func apply(inverse op: Op) {
        switch op {
        case .insert(let s): for _ in s { base.deleteBackward() }
        case .delete(let s): base.insertText(s)
        }
    }
}
