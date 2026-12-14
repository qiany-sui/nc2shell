import Foundation

extension TransferEngine {
    func estimateUploadBytes(_ urls: [URL]) async throws -> UInt64? {
        try await transport.performEstimate {
            try self.estimatedSum(urls) { try self.estimateLocalTree($0, depth: 0) }
        }
    }

    func estimateDownloadBytes(_ paths: [String]) async throws -> UInt64? {
        try await transport.performEstimate {
            try self.estimatedSum(paths) { try self.estimateRemoteTree($0, depth: 0) }
        }
    }

    private func estimatedSum<T>(_ sources: [T], estimate: (T) throws -> UInt64?) throws -> UInt64? {
        var total: UInt64 = 0
        for source in sources {
            try transport.waitUntilResumed()
            guard let bytes = try estimate(source) else { return nil }
            let sum = total.addingReportingOverflow(bytes)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        return total
    }

    private func estimateLocalTree(_ url: URL, depth: Int) throws -> UInt64? {
        try transport.waitUntilResumed()
        guard depth < 64, url.isFileURL else { return nil }
        let manager = FileManager.default
        let attributes = try manager.attributesOfItem(atPath: url.path)
        switch attributes[.type] as? FileAttributeType {
        case .typeRegular:
            guard let size = attributes[.size] as? NSNumber, size.int64Value >= 0 else { return nil }
            return size.uint64Value
        case .typeDirectory:
            let children = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            return try estimatedSum(children) { try self.estimateLocalTree($0, depth: depth + 1) }
        default:
            return nil
        }
    }

    private func estimateRemoteTree(_ path: String, depth: Int) throws -> UInt64? {
        try transport.waitUntilResumed()
        guard depth < 64 else { return nil }
        try remoteFS.requireDirectory((path as NSString).deletingLastPathComponent)
        let item = try remoteFS.stat(path)
        switch item.kind {
        case .file:
            return item.hasSize ? item.size : nil
        case .directory:
            try remoteFS.requireDirectory(path)
            return try estimatedSum(remoteFS.readDirectory(path)) {
                try self.estimateRemoteTree(RemoteFile.join(path, $0.name), depth: depth + 1)
            }
        default:
            return nil
        }
    }
}
