import CryptoKit
import Foundation

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

// 私钥只从标准输入读取。生成时标准输出仅用于重定向到受保护的文件。
let arguments = CommandLine.arguments
if arguments.count == 2, arguments[1] == "generate" {
    guard isatty(STDOUT_FILENO) == 0 else { fail("请将私钥重定向到仓库以外的安全文件。") }
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
    exit(0)
}
guard let input = readLine(), let data = Data(base64Encoded: input),
    let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
else { fail("缺少有效的更新签名私钥。") }
let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
if arguments.count == 2, arguments[1] == "public" {
    print(publicKey)
    exit(0)
}
guard arguments.count == 3, arguments[1] == "sign" else { fail("用法：generate、public 或 sign <校验文件>") }
guard ProcessInfo.processInfo.environment["MINIKEY_UPDATE_PUBLIC_KEY"] == publicKey else {
    fail("更新签名公钥与私钥不匹配。")
}
let file = URL(fileURLWithPath: arguments[2])
let signature = try key.signature(for: Data(contentsOf: file))
try signature.write(to: file.appendingPathExtension("sig"), options: .atomic)
