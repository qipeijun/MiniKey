<div align="center">

<h1>MiniKey · 归航</h1>

<p>用 iPhone 一键远程重启 Mac，自动跟踪开机、解锁与上线全过程。</p>

<p>iOS 17+ · macOS 14+ · SwiftUI + Go · v0.8.0</p>

<p>
  <a href="#快速开始">快速开始</a> ·
  <a href="#外网重启怎么才能自动上线必读">外网重启方案</a> ·
  <a href="#安全边界">安全边界</a> ·
  <a href="https://github.com/qipeijun/MiniKey/releases/latest">下载最新版</a>
</p>

<img src="docs/images/dashboard.svg" alt="归航 v0.8.0 界面示意：左侧为一键重启首页，右侧为极简三步重启进度卡片" width="100%">

<p><sub>界面示意（对应 v0.8.0）· 左侧为配对后的首页待命状态，右侧为重启后的三步自动跟踪进度。</sub></p>

</div>

## 为什么做这个

家里或公司放了一台无人值守的 Mac mini，平时用远程桌面连它。偶尔卡住需要重启，重启后远程桌面连不上时，最难受的是完全不知道它卡在了哪一步：还没关机？停在文件保险箱密码界面？卡在系统登录界面？还是已经进桌面只是远程软件没起来？

**归航（MiniKey）** 就是用来解决这件事的：在手机上扫码配对一次，以后点一下「重启 Mac」刷脸确认，手机就会自动全程盯着这台 Mac 直到重新上线，并在需要解锁或登录桌面时直接给出入口。

## 主要功能

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>配对即用，一键重启</h3>
      <p>在 Mac 上打开「接收重启」，用 iPhone 扫一下二维码并点允许，回到首页就能直接点「重启 Mac · Face ID」。没有繁琐的前置演练门禁，每次重启前会自动实时核验主机身份与在线状态。</p>
    </td>
    <td width="50%" valign="top">
      <h3>极简三步，自动跟踪上线</h3>
      <p>重启后手机自动进入三步进度卡（带实时计时器），自动识别并适配三种结果：自动登录进桌面直接变绿完成；停在文件保险箱原地弹出解锁框；到达系统登录界面直接高亮「用 Jump Desktop 打开桌面」。</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>内置认证重启（跳过文件保险箱）</h3>
      <p>如果只有一台 Mac 且希望保留文件保险箱加密，可在 Mac 归航内输入一次密码「一键开启认证重启」。手机发起重启时自动执行苹果原生 <code>fdesetup authrestart</code> 跳过锁盘直达登录界面。</p>
    </td>
    <td width="50%" valign="top">
      <h3>局域网与 Tailscale 自动协同</h3>
      <p>全程走你自己的局域网或 Tailscale 私网，无任何第三方云端中转。支持 Tailscale MagicDNS 自动找回变更的 IP；在同一 Wi-Fi 下也会自动借助局域网地址完成锁盘解锁与远程桌面登录。</p>
    </td>
  </tr>
</table>

## 它是怎么连到 Mac 的

<img src="docs/images/network.svg" alt="归航私网三端口通信架构与三种 5G 外网重启上线方案" width="100%">

手机和 Mac 之间只走你自己的私网（**局域网** 或 **Tailscale**），没有云端中转服务器：

- **SSH（TCP `22`）**：核对 Mac 的 ED25519 主机指纹，以及在开启文件保险箱时远程解锁磁盘。
- **归航接收端（TCP `42462`）**：仅接收已配对设备的测试回执与重启请求，并通过启动标识（`kern.bootsessionuuid`）核实 Mac 是否真的完成了重启上线。
- **屏幕共享（TCP `5900`）**：检测登录界面远程桌面是否就绪，并一键拉起 Jump Desktop（iPhone）或系统屏幕共享（Mac）。

## 外网重启怎么才能自动上线？（必读）

> **先说一个很多用户容易误解的苹果系统限制：**
> 如果你的 Mac **开着文件保险箱（FileVault）**，且只装了**普通图形版 `Tailscale.app`**（登录后才启动），那么当 Mac 重启停在开机密码界面时，硬盘是加密锁死的，Tailscale 根本还没运行——此时手机用 **5G 外网直连** 是物理上连不上的，任何软件都无法绕过。

想要在 **5G 外网** 点一下「重启 Mac」后顺利恢复上线，请按你的实际条件任选下面一种方案：

| 方案 | 保留文件保险箱 | 需额外硬件 | 5G 外网体验 | 停电/异常重启后 |
| --- | :---: | :---: | --- | --- |
| **A. 关闭文件保险箱 + 开启自动登录** | 否 | 不需要 | **最省心**：点一下重启，1～2 分钟全自动回桌面、归航和远程软件全部上线 | 来电也能自动上线 |
| **B. 认证重启 + 登录前 `tailscaled`（推荐单机保留加密）** | **是** | 不需要 | 点一下跳过锁盘直达登录界面 → 手机点「用 Jump Desktop 打开桌面」登录即上线 | 停电硬重启仍会停在锁盘 |
| **C. 同局域网加一台 Tailscale 子网路由**（Apple TV / 软路由等） | **是** | 需要 1 台 | 点一下重启 → 5G 经子网路由直接解锁文件保险箱 → 登录桌面 | **停电重启也能 5G 远程解锁** |
| **D. 仅同一 Wi-Fi 使用** | **是** | 不需要 | 手机和 Mac 在同一 Wi-Fi 时，可原地远程解锁文件保险箱并登录桌面 | 仅同 Wi-Fi 可解锁 |

### 方案 B（保留文件保险箱 + 单台 Mac）两步配置

1. **开启认证重启**：在 Mac 归航打开「接收重启」→ 在「跳过文件保险箱重启」卡片中输入一次本机密码，点 **「一键开启」**（完成一次管理员弹窗授权，自动无重启校验密码后亮绿灯）。
2. **切换登录前 Tailscale 系统服务**：因为图形版 `Tailscale.app` 登录后才联网，需在 Mac 终端一次性切换为系统守护进程 `tailscaled`（归航卡片内也提供一键复制）：
   ```bash
   osascript -e 'quit app "Tailscale"' && brew install tailscale && sudo $(brew --prefix)/bin/tailscaled install-system-daemon && sudo $(brew --prefix)/bin/tailscale up
   ```
   切换完成后，归航卡片中两盏灯均变绿，并在「登录与启动设置」中打开「登录桌面时自动启动归航」，即可用 5G 实测重启上线。

## 安全边界

- **无公网暴露**：仅允许局域网和 Tailscale 私网（`100.64.0.0/10`）连接，拒绝公网地址。
- **每次重启单独确认**：配对长期有效（可随时在 Mac 单独撤销某台手机），但每次发起重启必须重新通过本机 Face ID 或 Touch ID 验证。
- **主机身份强校验**：每次连接都核对 Mac 的 ED25519 SSH 主机指纹和接收端公钥，不匹配立即阻断，切换线路无法绕过。
- **10 秒本地可取消**：Mac 收到重启请求后弹出 10 秒倒计时浮窗，现场可一键取消。
- **绝不静默重发**：断网、切后台或超时后只恢复查看进度，不会自动重发重启命令或密码。
- **认证重启最小权限**：Mac 端认证重启密码仅存于本机登录钥匙串、通过内存管道传入 `fdesetup` 不落盘；`sudoers` 仅放行 `fdesetup authrestart` 两条精确命令；认证失败时自动阻止降级为普通重启，避免把 Mac 锁死在文件保险箱界面。

## 系统要求

| 设备 | 要求 |
| --- | --- |
| 控制端（iPhone / Mac） | iOS 17+ 或 macOS 14+，支持 Face ID 或 Touch ID |
| 目标 Mac | macOS 14+，在「系统设置 → 通用 → 共享」中开启「远程登录」与「屏幕共享」 |
| 原生 SSH 解锁 FileVault（方案 C / D） | 目标 Mac 为 Apple 芯片，macOS 26+，启动阶段局域网可用 |

## 快速开始

1. **安装双端**
   - 从 [Releases](https://github.com/qipeijun/MiniKey/releases/latest) 下载最新版本的 Mac 通用包（`MiniKey-*-macOS-universal.zip`）和 iPhone 安装包（`MiniKey-*-iOS-unsigned.ipa`）。
   - Mac 安装包仅作本地签名、未经 Apple 公证，首次打开如被拦截请在「系统设置 → 隐私与安全性」中允许；iOS 安装包未签名，需用个人开发者账号签名安装（同时为主应用与 `.widget` 扩展签名），详见 [发布与签名说明](docs/development/release.md)。
2. **扫码配对**
   - 在 Mac 打开「远程登录」与「屏幕共享」，启动归航进入「接收重启」，选择你的连接方式（Tailscale 直连 / 局域网 / Tailscale 子网路由），屏幕自动生成配对二维码。
   - 在 iPhone 打开归航，点「扫码配对 Mac」，核对两端 8 位配对码并在 Mac 点「允许这台手机」。
3. **一键重启**
   - 配对完成后，在 Mac 按上方表格选好你的外网恢复方案（方案 A / B / C）。
   - 建议首次操作时人留在 Mac 旁，保存好文档，直接点手机首页的 **「重启 Mac」** 实测一次完整流程。

## 开发与测试

项目结构分为三部分：

| 目录 | 说明 |
| --- | --- |
| [Sources/App](Sources/App/) | SwiftUI 主程序（iPhone 与 Mac 共用，含 Mac 接收端与认证重启模块） |
| [Sources/Widget](Sources/Widget/) | iPhone 桌面小组件 |
| [Sources/Core](Sources/Core/) | Go 核心库（SSH 身份校验、FileVault 解锁、TCP 42462 接收端协议） |

在安装完整 Xcode 与 Go 1.26+ 的 macOS 环境下，可在根目录运行全量回归测试：

```bash
bash scripts/verify-core.sh
bash scripts/verify-update.sh
```
