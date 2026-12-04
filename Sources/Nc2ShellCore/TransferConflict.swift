import Foundation

public struct TransferConflict: Sendable {
    public let sourcePath: String
    public let destinationPath: String
    public let sourceIsDirectory: Bool
    public let destinationIsDirectory: Bool
    public let canKeepBoth: Bool
    public let sourceSize: UInt64?
    public let destinationSize: UInt64?
    public let sourceModifiedTime: UInt32?
    public let destinationModifiedTime: UInt32?

    public init(sourcePath: String, destinationPath: String, sourceIsDirectory: Bool,
                destinationIsDirectory: Bool, canKeepBoth: Bool, sourceSize: UInt64? = nil,
                destinationSize: UInt64? = nil, sourceModifiedTime: UInt32? = nil,
                destinationModifiedTime: UInt32? = nil) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.sourceIsDirectory = sourceIsDirectory
        self.destinationIsDirectory = destinationIsDirectory
        self.canKeepBoth = canKeepBoth
        self.sourceSize = sourceSize
        self.destinationSize = destinationSize
        self.sourceModifiedTime = sourceModifiedTime
        self.destinationModifiedTime = destinationModifiedTime
    }
}

public enum TransferConflictChoice: Sendable {
    case replace, skip, keepBoth, merge, cancel
}

public typealias TransferConflictResolver = @Sendable (TransferConflict) async throws -> TransferConflictChoice

public struct TransferResult: Sendable {
    public let bytes: UInt64
    public let skippedCount: Int

    public init(bytes: UInt64, skippedCount: Int) {
        self.bytes = bytes
        self.skippedCount = skippedCount
    }
}
