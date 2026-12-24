import Foundation

public struct StagedStripMetadata: Sendable, Equatable {
    public let id: UUID
    public let height: Int
    public let isSpilledToDisk: Bool
}

public enum PreviewFocusEdge: Sendable, Equatable {
    case top
    case bottom
}

public enum StripStagingError: LocalizedError {
    case invalidDimensions
    case stripOutOfRange
    case diskWriteFailed
    case diskMapFailed
    case imageAssemblyFailed
    case sessionPurged
    case sessionSealed

    public var isFatalStorageError: Bool {
        self == .diskWriteFailed || self == .sessionPurged
    }

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions: "分片图像尺寸无效"
        case .stripOutOfRange: "分片索引越界或长度不匹配"
        case .diskWriteFailed: "长截图磁盘分片写入失败"
        case .diskMapFailed: "长截图磁盘分片加密读取失败"
        case .imageAssemblyFailed: "长截图最终图像合成失败"
        case .sessionPurged: "长截图会话已清理，无法继续读写"
        case .sessionSealed: "长截图会话已封存，无法继续写入"
        }
    }
}

