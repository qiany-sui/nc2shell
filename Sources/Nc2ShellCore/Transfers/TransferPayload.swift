import Foundation
import CryptoKit

extension TransferEngine {
    func transferFile(_ record: inout Record, key: String, journal: TransferJournal, bytes: inout UInt64, progress: Progress) throws {
        guard let temporary = try storage.metadata(record.temporary, remote: record.upload), !temporary.directory,
              let length = temporary.size, length >= record.offset,
              record.sourceSnapshot.size.map({ length <= $0 }) ?? true else { throw SFTPError.message("续传暂存文件大小或类型已变化。") }
        if !record.upload {
            guard let identity = record.localTemporaryIdentity else { throw SFTPError.message("检查点缺少本地暂存文件身份，不能安全续传。") }
            try storage.requireLocalTemporary(record.temporary, identity: identity)
        }
        func advance(_ count: UInt64) throws {
            let (total, overflow) = bytes.addingReportingOverflow(count)
            guard !overflow else { throw SFTPError.message("检查点累计进度超出可用范围。") }
            bytes = total
        }

        var hash = SHA256()
        var confirmedLength = length
        if length > 0 {
            if record.upload {
                hash = try storage.hash(record.temporary, remote: true, limit: length).0
                let original = try storage.hash(record.source, remote: false, limit: length)
                guard storage.digest(hash) == storage.digest(original.0) else { throw SFTPError.message("远端续传片段内容校验失败，已变化。") }
                // 窗口内已经写到远端但未保存检查点的尾部不算复用，仍从连续确认偏移重发。
                confirmedLength = record.offset
                hash = try storage.hash(record.source, remote: false, limit: confirmedLength).0
            } else {
                // 每次 WRITE 后立即保存，未记录尾部最多是一块；必须独立核对，不能凭长度追加。
                guard length - record.offset <= 32768 else { throw SFTPError.message("本地续传片段含过多未确认内容。") }
                hash = try storage.hash(record.temporary, remote: false, limit: record.offset).0
                guard (record.offset == 0 && record.prefixDigest == nil) || storage.digest(hash) == record.prefixDigest else {
                    throw SFTPError.message("本地续传片段内容校验失败，已变化。")
                }
                let source = try storage.open(record.source, remote: true, writing: false)
                let local = try storage.open(record.temporary, remote: false, writing: false, identity: record.localTemporaryIdentity)
                defer { try? storage.close(source); try? storage.close(local) }
                if length > record.offset {
                    let count = Int(length - record.offset)
                    let tail = try storage.readExactly(local, offset: record.offset, count: count)
                    guard try storage.readExactly(source, offset: record.offset, count: count) == tail else {
                        throw SFTPError.message("本地未确认尾部与远端来源不符，不能安全续传。")
                    }
                    hash.update(data: tail)
                }
                // 只读取首尾边界块，避免为了恢复下载再次读取全部远端数据。
                for offset in Set([UInt64(0), length > 32768 ? length - 32768 : 0]) {
                    let count = Int(min(32768, length - offset))
                    guard try storage.readExactly(source, offset: offset, count: count) == storage.readExactly(local, offset: offset, count: count) else {
                        throw SFTPError.message("远端来源边界内容已变化。")
                    }
                }
                if let identity = record.localTemporaryIdentity { try storage.requireLocalTemporary(record.temporary, identity: identity) }
            }
            record.offset = confirmedLength; record.prefixDigest = storage.digest(hash); try journal.save(record, key: key)
            try advance(confirmedLength); journal.onReusedBytes(confirmedLength); progress(bytes)
        }
        let source = try storage.open(record.source, remote: !record.upload, writing: false)
        defer { try? storage.close(source) }
        let target = try storage.open(record.temporary, remote: record.upload, writing: true, identity: record.localTemporaryIdentity)
        var closed = false
        defer { if !closed { try? storage.close(target) } }
        var offset = confirmedLength
        func confirmed(_ start: UInt64, _ data: Data) throws {
            hash.update(data: data); offset = start + UInt64(data.count)
            guard record.sourceSnapshot.size.map({ offset <= $0 }) ?? true else { throw SFTPError.message("来源大小已变化。") }
            record.offset = offset; record.prefixDigest = storage.digest(hash)
            try journal.save(record, key: key)
            try advance(UInt64(data.count)); progress(bytes)
        }
        switch (source, target) {
        case (.local(let file), .remote(let handle)):
            try transport.uploadPayload(file, handle: handle, offset: offset, confirmed: confirmed)
        case (.remote(let handle), .local(let file)):
            try transport.readPayload(handle, offset: offset, limit: record.sourceSnapshot.size) { start, data in
                try transport.waitUntilResumed()
                // 文件可以被原样移回同名目录，仅核对打开的句柄无法发现祖先目录已被替换。
                try journal.requireDownloadDirectories(using: storage)
                try storage.write(data, to: file, offset: start, localPath: record.temporary, identity: record.localTemporaryIdentity, synchronize: journal.checkpoint != nil)
                try confirmed(start, data)
            }
        default: throw SFTPError.message("续传来源与目标类型无效。")
        }
        guard record.sourceSnapshot.size.map({ offset == $0 }) ?? true else { throw SFTPError.message("来源长度已变化。") }
        if record.upload, record.sourceSnapshot.digest != storage.digest(hash) { throw SFTPError.message("上传过程中来源内容已变化。") }
        if let identity = record.localTemporaryIdentity { try storage.requireLocalTemporary(record.temporary, identity: identity) }
        try storage.close(target); closed = true
    }
}
