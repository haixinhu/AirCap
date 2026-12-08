import CoreGraphics
import Foundation

public struct AnnotationHistory: Sendable {
    public let maxCount: Int
    public let maxUniqueImageBytes: Int
    public let minRetainedCount: Int

    private var undoStack: [AnnotationDocument] = []
    private var redoStack: [AnnotationDocument] = []

    private enum TrimContext {
        case push
        case undo
        case redo
    }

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
        Self.uniqueImageBytes(in: undoStack, and: redoStack)
    }

    public mutating func push(_ snapshot: AnnotationDocument) {
        undoStack.append(snapshot)
        redoStack.removeAll(keepingCapacity: false)
        trimIfNeeded(context: .push)
    }

    public mutating func undo(current: AnnotationDocument) -> AnnotationDocument? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        trimIfNeeded(context: .undo)
        return previous
    }

    public mutating func redo(current: AnnotationDocument) -> AnnotationDocument? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        trimIfNeeded(context: .redo)
        return next
    }

    public mutating func clear() {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
    }

    private mutating func trimIfNeeded(context: TrimContext) {
        while undoStack.count > maxCount {
            undoStack.removeFirst()
        }
        while redoStack.count > maxCount {
            redoStack.removeFirst()
        }

        while (undoStack.count + redoStack.count) > minRetainedCount && estimatedUniqueImageBytes > maxUniqueImageBytes {
            switch context {
            case .push:
                guard undoStack.count > minRetainedCount else { return }
                undoStack.removeFirst()
            case .undo:
                // Always preserve redoStack.last so immediate redo remains intact.
                if undoStack.count > minRetainedCount {
                    undoStack.removeFirst()
                } else if redoStack.count > 1 {
                    redoStack.removeFirst()
                } else if !undoStack.isEmpty {
                    undoStack.removeFirst()
                } else {
                    return
                }
            case .redo:
                // Always preserve undoStack.last so immediate undo remains intact.
                if undoStack.count > minRetainedCount {
                    undoStack.removeFirst()
                } else if redoStack.count > 1 {
                    redoStack.removeFirst()
                } else if undoStack.count > 1 {
                    undoStack.removeFirst()
                } else if !redoStack.isEmpty {
                    redoStack.removeFirst()
                } else {
                    return
                }
            }
        }
    }

    private static func uniqueImageBytes(in undoStack: [AnnotationDocument], and redoStack: [AnnotationDocument]) -> Int {
        var seen: Set<ObjectIdentifier> = []
        var total = 0

        func account(_ image: CGImage) {
            let id = ObjectIdentifier(image)
            if seen.insert(id).inserted {
                total += image.bytesPerRow * image.height
            }
        }

        for doc in undoStack {
            account(doc.image)
            if let source = doc.uncroppedSource {
                account(source.image)
            }
        }
        for doc in redoStack {
            account(doc.image)
            if let source = doc.uncroppedSource {
                account(source.image)
            }
        }
        return total
    }
}
