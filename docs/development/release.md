# MiniKey双端发布

在仓库的Actions页面选择 **MiniKey Release → Run workflow**，选择已推送的目标分支。首次使用前，默认分支需要包含[工作流](../../.github/workflows/release.yml)和完整源码。也可以在仓库内运行以下命令。

```bash
gh workflow run release.yml --ref main
```

版本留空时读取 [App配置](../../Config/App/MiniKey.xcconfig) 中的 `MARKETING_VERSION`。要指定本次构建版本，追加 `-f version=0.6.1`。版本号使用三段数字，统一应用到主程序和Widget，不回写源码。已存在的版本标签不会被覆盖。

## 应用更新签名

正式发布使用同一对Ed25519密钥。仓库Actions变量 `MINIKEY_UPDATE_PUBLIC_KEY` 存放Base64公钥，Secret `MINIKEY_UPDATE_PRIVATE_KEY` 存放Base64私钥。发布脚本将公钥写入Mac应用再执行本地签名，私钥仅用于签署校验清单。缺少配置、密钥不匹配或签名校验失败会阻止发布。不要更换已有密钥，否则已安装的客户端无法验证新版。

仅在新仓库首次配置时使用以下命令，私钥须保存在仓库外并妥善备份。已有密钥时使用原备份恢复，禁止覆盖。

```bash
umask 077
folder="$HOME/Library/Application Support/MiniKey/ReleaseSigning"
mkdir -p "$folder"
key="$folder/update-ed25519.key"
(set -C; swift scripts/sign-update.swift generate > "$key") &&
  swift scripts/sign-update.swift public < "$key"
```

将输出的公钥配置为上述变量，私钥文件通过标准输入交给 `gh secret set MINIKEY_UPDATE_PRIVATE_KEY < "$key"`。更新签名仅供归航验证下载内容，Mac仍使用本地应用签名，iOS安装前仍需自行签名。

## 发布流程

1. 在macOS上运行 [核心测试](../../scripts/verify-core.sh)，然后用同一个提交构建macOS和iOS真机Release包。
2. 校验版本、架构、Mac签名、Widget和压缩包，生成SHA-256校验文件及其Ed25519签名。任一步失败即停止。
3. 发布任务验证签名并重新校验文件，将 `v<版本号>` 指向构建提交，创建GitHub Release。仅发布任务使用仓库内容写权限。
4. 在Release页核对标签、提交和下列四个附件。下载到同一目录后运行 `shasum -a 256 -c SHA256SUMS`。

| 附件（以0.6.0为例） | 使用说明 |
| --- | --- |
| `MiniKey-0.6.0-macOS-universal.zip` | 解压为MiniKey.app，支持Apple芯片和Intel。仅作本地签名，未经Apple公证，系统可能阻止首次打开。 |
| `MiniKey-0.6.0-iOS-unsigned.ipa` | 包含主应用和Widget。安装前先签名Widget，再签名主应用，使用相同团队和各自的描述文件。Widget的Bundle ID为主应用ID追加 `.widget`。 |
| `SHA256SUMS` | 两份安装包的SHA-256摘要。 |
| `SHA256SUMS.sig` | 对原始校验文件的Ed25519二进制签名，供Mac应用内更新使用。 |

## 本地复验

安装完整Xcode、相应SDK和Go 1.26或更高版本。在仓库根目录运行以下脚本。

```bash
bash scripts/verify-core.sh
bash scripts/verify-update.sh
bash scripts/build-release.sh
```

[打包脚本](../../scripts/build-release.sh) 将文件写入 `build/release/<版本号>/`，不会上传。完整的签名、权限和设备验证见[真机验收清单](../guides/验收清单.md)。


## 升级验收

1. 手动安装首个包含更新公钥的正式版到可写的「应用程序」目录。旧版或缺少更新公钥的本地构建需要先手动升级。
2. 发布更高版本后，从Mac应用菜单或菜单栏选择「检查更新」，确认显示正确版本。安装后核对应用自动重新打开、版本号、配对和接收状态。系统拒绝写入或启动时按界面提示处理。使用本地签名时，系统可能要求重新授权。
3. 在设备任务或重启倒计时期间确认安装受阻。下载完成前收到请求也应保留请求。
4. iPhone从「更多 → 检查更新」下载对应IPA，沿用原团队与Bundle ID签名覆盖安装，核对Widget和设备资料。
