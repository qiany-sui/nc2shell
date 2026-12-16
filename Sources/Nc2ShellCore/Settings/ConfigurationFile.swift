import Foundation
import Darwin

/// 保留实际读入的文件版本，包括“不存在”，避免旧表单覆盖其他窗口或外部程序的修改。
package struct ConfigurationRevision: Equatable {
    fileprivate let url: URL
    package let data: Data?

    fileprivate init(url: URL, data: Data?) {
        self.url = url
        self.data = data
    }

    fileprivate init(reading url: URL) throws {
        do { self.init(url: url, data: try Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { self.init(url: url, data: nil) }
    }

    package func requireUnchanged() throws {
        guard try ConfigurationRevision(reading: url) == self else {
            throw ProfileError("配置文件已在其他位置修改，请重新载入后再保存：\(url.path)")
        }
    }

    package func restore(replacing current: ConfigurationRevision) throws {
        guard url == current.url else { throw ProfileError("配置文件路径不匹配。") }
        try current.requireUnchanged()
        if let data { try data.write(to: url, options: .atomic) }
        else { try FileManager.default.removeItem(at: url) }
    }
}

package struct ConfigurationFile<Value: Codable> {
    package let url: URL
    package let initial: Value
    private let validate: (Value) throws -> Value

    package init(url: URL, initial: Value, validate: @escaping (Value) throws -> Value) {
        self.url = url
        self.initial = initial
        self.validate = validate
    }

    package func read() throws -> (value: Value, revision: ConfigurationRevision) {
        let revision = try ConfigurationRevision(reading: url)
        guard let data = revision.data else { return (initial, revision) }
        return (try validate(JSONDecoder().decode(Value.self, from: data)), revision)
    }

    package func withLock<T>(_ work: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = try StorageFileLock(url.appendingPathExtension("lock"), protecting: "配置文件")
        return try withExtendedLifetime(lock) {
            try requireRegularOrAbsent()
            return try work()
        }
    }

    package func requireRegularOrAbsent() throws {
        var info = Darwin.stat()
        if lstat(url.path, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 { return }
        } else if errno == ENOENT { return }
        throw ProfileError("无法确认配置文件身份，请检查：\(url.path)")
    }

    @discardableResult
    package func saveLocked(_ value: Value, replacing revision: ConfigurationRevision? = nil) throws -> ConfigurationRevision {
        try withLock { try save(value, replacing: revision) }
    }

    package func prepared(_ value: Value) throws -> ConfigurationRevision {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try ConfigurationRevision(url: url, data: encoder.encode(validate(value)))
    }

    package func validatedRevision(_ data: Data?) throws -> ConfigurationRevision {
        if let data { _ = try validate(JSONDecoder().decode(Value.self, from: data)) }
        return ConfigurationRevision(url: url, data: data)
    }

    @discardableResult
    package func save(_ value: Value, replacing revision: ConfigurationRevision? = nil) throws -> ConfigurationRevision {
        let expected = try revision ?? read().revision
        guard expected.url == url else { throw ProfileError("配置文件路径不匹配。") }
        let next = try prepared(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 凭据写入、表单校验和编码均可能耗时，在替换前再次核对。
        try next.restore(replacing: expected)
        return next
    }
}
