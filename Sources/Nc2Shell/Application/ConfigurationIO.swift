import Foundation
import Nc2ShellCore

// 同一应用中的配置和钥匙串提交串行执行，避免阻塞主线程及 Swift 协作线程池。
enum ConfigurationIO {
    static let queue = DispatchQueue(label: "nc2shell.configuration", qos: .userInitiated)

    static func read<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    static func perform<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await read { Result(catching: work) }.get()
    }
}

struct LoadedConfiguration<Value: Codable> {
    let file: ConfigurationFile<Value>
    let value: Value
    let revision: ConfigurationRevision?
    let error: String?

    init(_ file: ConfigurationFile<Value>, failure: Error? = nil) {
        self.file = file
        do {
            if let failure { throw failure }
            let snapshot = try file.read()
            value = snapshot.value
            revision = snapshot.revision
            error = nil
        } catch {
            value = file.initial
            revision = nil
            self.error = error.localizedDescription
        }
    }
}
