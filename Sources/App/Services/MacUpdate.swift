#if os(macOS)
import CryptoKit
import Foundation

struct MacUpdate {
    let version: String
    let archive: URL
    let publicKey: String
    let bundleID: String

    static func failure(_ reason: String) -> NSError {
        NSError(domain: "MiniKey.Update", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
    }

    /// 先验证发布者对整个清单的签名，再核对本版本、本平台的完整文件名和摘要。
    func verify(_ data: Data, checksums: Data, signature: Data) throws {
        guard let bytes = Data(base64Encoded: publicKey),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes),
            key.isValidSignature(signature, for: checksums)
        else { throw Self.failure("更新签名无效，已停止安装。") }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let line = "\(digest)  MiniKey-\(version)-macOS-universal.zip"
        guard String(decoding: checksums, as: UTF8.self).split(separator: "\n").contains(Substring(line))
        else { throw Self.failure("更新包与签名清单不符，请重新下载。") }
    }

    private func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode
            throw Self.failure("无法下载 \(url.lastPathComponent)（HTTP \(status.map(String.init) ?? "未知")），请检查发布附件。")
        }
        return data
    }

    /// 在非主线程下载、验签和解压。临时目录与当前应用位于同一卷，供原子交换使用。
    func prepare(in directory: URL) async throws -> URL {
        let manifest = archive.deletingLastPathComponent().appendingPathComponent("SHA256SUMS")
        let sums = try await fetch(manifest)
        let signature = try await fetch(manifest.appendingPathExtension("sig"))
        let data = try await fetch(archive)
        try Task.checkCancellation()
        try verify(data, checksums: sums, signature: signature)
        return try unpack(data, in: directory)
    }

    func unpack(_ data: Data, in directory: URL) throws -> URL {
        let zip = directory.appendingPathComponent("update.zip")
        try data.write(to: zip, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: zip) }
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path])
        let app = directory.appendingPathComponent("MiniKey.app")
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path])
        let plist = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == bundleID,
            info?["CFBundleShortVersionString"] as? String == version,
            info?["MiniKeyUpdatePublicKey"] as? String == publicKey
        else { throw Self.failure("新版的应用标识、版本或更新公钥不匹配，已停止安装。") }
        return app
    }

    private func run(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Self.failure("解压或应用签名检查失败（\(path)，\(process.terminationStatus)）。")
        }
    }

    /// 只清理交换后的临时应用。恢复失败时保留旧应用供手动恢复。
    @MainActor
    static func replace(current: URL, staged: URL, launch: () async throws -> Void) async throws {
        var keepBackup = false
        defer {
            if !keepBackup { try? FileManager.default.removeItem(at: staged) }
        }
        try swap(current, staged)
        do {
            try await launch()
        } catch {
            do {
                try swap(current, staged)
            } catch {
                keepBackup = true
                throw failure("新版启动失败，旧版保留在 \(staged.path)。\(error.localizedDescription)")
            }
            throw failure("新版启动失败，已恢复旧版。\(error.localizedDescription)")
        }
    }

    /// 交换后旧版留在原临时位置，启动失败时再交换一次即可恢复。
    private static func swap(_ current: URL, _ staged: URL) throws {
        guard renamex_np(current.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            let reason = String(cString: strerror(errno))
            throw failure("无法替换应用（\(reason)）。请确认归航已放在可写的应用程序目录。")
        }
    }
}
#endif
