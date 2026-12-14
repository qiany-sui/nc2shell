import Foundation

public struct TransferAttributeOptions: Codable, Equatable, Sendable {
    public var preservePermissions: Bool
    public var preserveModificationTime: Bool
    public var isEnabled: Bool { preservePermissions || preserveModificationTime }

    public init(preservePermissions: Bool = false, preserveModificationTime: Bool = false) {
        self.preservePermissions = preservePermissions
        self.preserveModificationTime = preserveModificationTime
    }
}
