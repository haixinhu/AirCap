import CoreGraphics
import Foundation

public struct AnnotationHistory: Sendable {
    public let maxCount: Int
    public let maxUniqueImageBytes: Int
    public let minRetainedCount: Int

    private var undoStack: [AnnotationDocument] = []
    private var redoStack: [AnnotationDocument] = []

    public init(
        maxCount: Int = 30,
        maxUniqueImageBytes: Int = 256 * 1024 * 1024,
        minRetainedCount: Int = 4
    ) {
        self.maxCount = max(1, maxCount)
        self.maxUniqueImageBytes = max(1, maxUniqueImageBytes)
        self.minRetainedCount = max(1, minRetainedCount)
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var undoCount: Int { undoStack.count }
    public var redoCount: Int { redoStack.count }

    public var estimatedUniqueImageBytes: Int {
        Self.uniqueImageBytes(in: undoStack)
    }

    public mutating func push(_ snapshot: AnnotationDocument) {
        undoStack.append(snapshot)
        redoStack.removeAll(keepingCapacity: false)
        trimIfNeeded()
    }

    public mutating func undo(current: AnnotationDocument) -> AnnotationDocument? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    public mutating func redo(current: AnnotationDocument) -> AnnotationDocument? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        trimIfNeeded()
        return next
    }

    public mutating func clear() {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
    }

    private mutating func trimIfNeeded() {
        while undoStack.count > maxCount {
            undoStack.removeFirst()
        }
        while undoStack.count > minRetainedCount && Self.uniqueImageBytes(in: undoStack) > maxUniqueImageBytes {
            undoStack.removeFirst()
        }
    }

    private static func uniqueImageBytes(in stack: [AnnotationDocument]) -> Int {
        var seen: Set<ObjectIdentifier> = []
        var total = 0
        for doc in stack {
            let id = ObjectIdentifier(doc.image)
            if seen.insert(id).inserted {
                total += doc.image.bytesPerRow * doc.image.height
            }
        }
        return total
    }
}
