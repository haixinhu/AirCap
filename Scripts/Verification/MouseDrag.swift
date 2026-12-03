import CoreGraphics
import Foundation

let values = CommandLine.arguments.dropFirst().compactMap(Double.init)
guard values.count == 4 else { fatalError("startX startY endX endY") }
let start = CGPoint(x: values[0], y: values[1])
let end = CGPoint(x: values[2], y: values[3])
guard CGPreflightPostEventAccess() else { fatalError("Missing event posting permission") }

func post(_ type: CGEventType, at point: CGPoint) {
    let event = CGEvent(
        mouseEventSource: nil,
        mouseType: type,
        mouseCursorPosition: point,
        mouseButton: .left
    )
    event?.post(tap: .cghidEventTap)
}

post(.mouseMoved, at: start)
usleep(150_000)
post(.leftMouseDown, at: start)
for index in 1...12 {
    let progress = Double(index) / 12
    post(.leftMouseDragged, at: CGPoint(
        x: start.x + (end.x - start.x) * progress,
        y: start.y + (end.y - start.y) * progress
    ))
    usleep(25_000)
}
post(.leftMouseUp, at: end)
