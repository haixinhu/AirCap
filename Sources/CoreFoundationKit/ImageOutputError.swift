import Foundation

public enum ImageOutputError: LocalizedError, Sendable {
    case encodingFailed(format: String)
    case compositionFailed
    case saveCancelled
    case pasteboardWriteFailed

    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let format): "无法编码 \(format) 图像"
        case .compositionFailed: "无法合成图像"
        case .saveCancelled: "已取消保存"
        case .pasteboardWriteFailed: "系统剪贴板拒绝写入"
        }
    }
}
