import Foundation

@main
struct UpdateTests {
    static func rejects(_ operation: () throws -> Void) {
        do {
            try operation()
            fatalError("应当拒绝此输入")
        } catch {}
    }

    static func checkRelease() throws {
        func check(_ version: String, _ installed: String = "0.9.1", status: Int = 200,
            prerelease: Bool = false, asset: String = "macOS-universal.zip") throws -> ReleaseCheck {
            let json = """
            {"tag_name":"v\(version)","draft":false,"prerelease":\(prerelease),
             "assets":[{"name":"MiniKey-\(version)-\(asset)","state":"uploaded"}]}
            """
            return try ReleaseCheck.parse(Data(json.utf8), status: status, installed: installed)
        }
        guard case .available("0.10.0", let address) = try check("0.10.0"),
            address.absoluteString == "https://github.com/qipeijun/MiniKey/releases/download/v0.10.0/MiniKey-0.10.0-macOS-universal.zip",
            case .current = try check("0.9.1"), case .current = try check("0.9.0"),
            case .unpublished = try check("", status: 404)
        else { fatalError("版本判断失败") }
        rejects { _ = try check("0.10.0", prerelease: true) }
        rejects { _ = try check("0.10.0", asset: "iOS-unsigned.ipa") }
        rejects { _ = try check("0.10.0", "unknown") }
        for tag in ["1.0", "1.0.1-beta", "1..0", "1.0.-1", "../1.0.0"] {
            rejects { _ = try check(tag) }
        }
        for status in [403, 429, 500] { rejects { _ = try check("", status: status) } }
        print("PASS 正式版、数字版本比较、平台附件和异常响应")
    }

    @MainActor static func main() async throws {
        try checkRelease()
        let files = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let archive = root.appendingPathComponent("MiniKey-0.10.0-macOS-universal.zip")
        let data = try Data(contentsOf: archive)
        let sums = try Data(contentsOf: root.appendingPathComponent("SHA256SUMS"))
        let signature = try Data(contentsOf: root.appendingPathComponent("SHA256SUMS.sig"))
        let update = MacUpdate(version: "0.10.0", archive: archive,
            publicKey: CommandLine.arguments[2], bundleID: "local.minikey.fixture")
        try update.verify(data, checksums: sums, signature: signature)
        rejects { try update.verify(data + Data([1]), checksums: sums, signature: signature) }
        rejects { try update.verify(data, checksums: sums + Data([1]), signature: signature) }
        rejects { try update.verify(data, checksums: sums, signature: Data(repeating: 0, count: 64)) }
        print("PASS 发布脚本签名、拒绝损坏的安装包、清单和签名")

        let current = root.appendingPathComponent("installed.app")
        try files.createDirectory(at: current, withIntermediateDirectories: false)
        let old = current.appendingPathComponent("old")
        try Data().write(to: old)
        func stage() throws -> URL {
            let directory = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                appropriateFor: current, create: true)
            return try update.unpack(data, in: directory)
        }
        let first = try stage()
        defer { try? files.removeItem(at: first.deletingLastPathComponent()) }
        do {
            try await MacUpdate.replace(current: current, staged: first) {
                precondition(!files.fileExists(atPath: old.path))
                throw MacUpdate.failure("模拟启动失败")
            }
            fatalError("未报告启动错误")
        } catch {
            precondition(error.localizedDescription.contains("已恢复旧版"))
            precondition(files.fileExists(atPath: old.path))
        }
        let second = try stage()
        defer { try? files.removeItem(at: second.deletingLastPathComponent()) }
        try await MacUpdate.replace(current: current, staged: second) {
            precondition(files.fileExists(atPath: current.appendingPathComponent("Contents/MacOS/MiniKey").path))
        }
        precondition(!files.fileExists(atPath: old.path))
        precondition(!files.fileExists(atPath: second.path))
        print("PASS 解压、签名检查、原子替换、模拟启动失败恢复和成功清理")
    }
}
