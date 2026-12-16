import Foundation

/// 只查询公开正式版，不随请求发送配对信息或本机配置。
enum ReleaseCheck {
    /// 仓库尚无公开正式版。
    case unpublished
    /// 本机与最新版本相同或更高。
    case current
    /// 有更新，附带已核对平台和版本的下载地址。
    case available(version: String, url: URL)

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    static var installed: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static func latest() async throws -> ReleaseCheck {
        let url = URL(string: "https://api.github.com/repos/qipeijun/MiniKey/releases/latest")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        return try parse(data, status: (response as? HTTPURLResponse)?.statusCode, installed: installed)
    }

    static func parse(_ data: Data, status: Int?, installed: String?) throws -> ReleaseCheck {
        guard let installed, let local = components(installed) else {
            throw failure("无法读取归航的当前版本。")
        }
        switch status {
        case 404: return .unpublished
        case 403, 429: throw failure("GitHub 暂时限制访问，请稍后重试。")
        case 200: break
        default: throw failure("无法获取发行信息（HTTP \(status.map(String.init) ?? "未知")）。")
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
            !release.draft, !release.prerelease, release.tag_name.hasPrefix("v")
        else { throw failure("无法识别 GitHub 正式版信息。") }

        let version = String(release.tag_name.dropFirst())
        guard let remote = components(version) else { throw failure("发行版本号格式错误。") }
        guard local.lexicographicallyPrecedes(remote) else { return .current }
        #if os(macOS)
            let name = "MiniKey-\(version)-macOS-universal.zip"
        #else
            let name = "MiniKey-\(version)-iOS-unsigned.ipa"
        #endif
        guard release.assets.contains(where: { $0.name == name && $0.state == "uploaded" }) else {
            throw failure("归航 \(version) 尚未提供本平台的安装包。")
        }
        let base = "https://github.com/qipeijun/MiniKey/releases/download"
        return .available(version: version, url: URL(string: "\(base)/v\(version)/\(name)")!)
    }

    private static func components(_ version: String) -> [UInt]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [UInt] = []
        for part in parts {
            guard part.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt(part)
            else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "MiniKey.ReleaseCheck", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
