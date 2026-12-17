import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

#if os(macOS)
    import AppKit
    import Darwin
    import SystemConfiguration
#else
    import UIKit
#endif

/// 全局色彩与材质规范，适配浅色与深色模式。
enum MKTheme {
    /// 品牌深海青主色：浅色沉稳，深色适当提亮保证可读性。
    static var brand: Color {
        #if os(macOS)
            Color(
                nsColor: NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        ? NSColor(red: 0.14, green: 0.67, blue: 0.70, alpha: 1)
                        : NSColor(red: 0.03, green: 0.43, blue: 0.46, alpha: 1)
                })
        #else
            Color(
                uiColor: UIColor { traits in
                    traits.userInterfaceStyle == .dark
                        ? UIColor(red: 0.14, green: 0.67, blue: 0.70, alpha: 1)
                        : UIColor(red: 0.03, green: 0.43, blue: 0.46, alpha: 1)
                })
        #endif
    }

    /// 顶部设备舱与桌面小组件使用的深海渐变。
    static var heroGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.04, green: 0.15, blue: 0.21),
                Color(red: 0.04, green: 0.36, blue: 0.40),
            ],
            startPoint: .bottomLeading,
            endPoint: .topTrailing
        )
    }

    /// 页面底层画布色。
    static var canvas: Color {
        #if os(macOS)
            Color(nsColor: .windowBackgroundColor)
        #else
            Color(uiColor: .systemGroupedBackground)
        #endif
    }

    /// 卡片表面背景色。
    static var surface: Color {
        #if os(macOS)
            Color(nsColor: .controlBackgroundColor)
        #else
            Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    /// 次级胶囊与输入区底色。
    static var subtleFill: Color { .primary.opacity(0.055) }

    /// 卡片柔和描边色。
    static var border: Color { .primary.opacity(0.08) }
}

/// 兼容旧引用，统一指向自适应品牌主色。
let sea: Color = MKTheme.brand

/// 状态语义色调。
enum MKStatusTone {
    case neutral
    case online
    case warning
    case danger
    case active

    var foreground: Color {
        switch self {
        case .neutral: return .secondary
        case .online: return .green
        case .warning: return .orange
        case .danger: return .red
        case .active: return MKTheme.brand
        }
    }

    var background: Color {
        switch self {
        case .neutral: return .primary.opacity(0.08)
        case .online: return .green.opacity(0.14)
        case .warning: return .orange.opacity(0.15)
        case .danger: return .red.opacity(0.14)
        case .active: return MKTheme.brand.opacity(0.15)
        }
    }
}

/// 跨端剪贴板读写与轻提示工具。
@MainActor enum MKClipboard {
    static func copy(_ text: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #else
            UIPasteboard.general.string = text
        #endif
    }

    static func paste() -> String? {
        #if os(macOS)
            NSPasteboard.general.string(forType: .string)
        #else
            UIPasteboard.general.string
        #endif
    }
}

/// 智能提取 SSH 主机指纹：允许用户直接粘贴完整的 `ssh-keygen -lf` 输出行。
enum MKFingerprintParser {
    static func extract(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for token in trimmed.split(whereSeparator: \.isWhitespace) where token.hasPrefix("SHA256:") {
            return String(token)
        }
        return trimmed
    }
}

/// 跨版本液态玻璃融合容器：在 iOS 26 / macOS 26+ 启用原生 GlassEffectContainer，
/// 旧系统透明直通，保证一套布局代码全版本兼容。
@MainActor struct MKGlassContainer<Content: View>: View {
    var spacing: CGFloat? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}

extension View {
    /// 跨版本玻璃按钮样式：26/27 系统启用原生 .glass / .glassProminent，旧系统回退 .bordered / .borderedProminent。
    @ViewBuilder
    func mkGlassButtonStyle(prominent: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if prominent {
                if let tint {
                    self.buttonStyle(.glassProminent).tint(tint)
                } else {
                    self.buttonStyle(.glassProminent)
                }
            } else {
                if let tint {
                    self.buttonStyle(.glass).tint(tint)
                } else {
                    self.buttonStyle(.glass)
                }
            }
        } else {
            if prominent {
                if let tint {
                    self.buttonStyle(.borderedProminent).tint(tint)
                } else {
                    self.buttonStyle(.borderedProminent)
                }
            } else {
                if let tint {
                    self.buttonStyle(.bordered).tint(tint)
                } else {
                    self.buttonStyle(.bordered)
                }
            }
        }
    }

    /// 深海渐变设备舱上的通透液态玻璃胶囊（26/27 使用 .clear 玻璃保留渐变折射，旧系统回退半透明白底）。
    @ViewBuilder
    func mkHeroGlassCapsule(interactive: Bool = true) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(
                interactive ? .clear.interactive() : .clear,
                in: Capsule(style: .continuous)
            )
        } else {
            self
                .background(.white.opacity(interactive ? 0.14 : 0.16), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                )
        }
    }

    /// 通用控制层液态玻璃表面（遵循 Apple Liquid Glass HIG：仅用于控制件、快捷磁贴、胶囊与浮窗）。
    @ViewBuilder
    func mkControlGlass<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        fallbackFill: Color = MKTheme.surface,
        fallbackStroke: Color = MKTheme.border
    ) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(
                Glass.regular.tint(tint).interactive(interactive),
                in: shape
            )
        } else {
            self
                .background(shape.fill(fallbackFill))
                .overlay(shape.strokeBorder(fallbackStroke, lineWidth: 1))
        }
    }
}

/// 统一视觉卡片容器（信息内容层保持干净通透实体，不滥用液态玻璃以保证文字清晰可读）。
struct SurfaceCard<Content: View>: View {
    var spacing: CGFloat = 14
    var padding: CGFloat = 18
    var tint: Color? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(tint?.opacity(0.08) ?? MKTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(tint?.opacity(0.28) ?? MKTheme.border, lineWidth: 1)
            )
    }
}

/// 兼容旧组件名。
struct Panel<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        SurfaceCard(content: content)
    }
}

/// 精致呼吸信标圆点：活跃时向外柔和扩散水波纹光环，开启「减弱动态效果」时保持静止。
struct MKBeaconDot: View {
    let color: Color
    var active: Bool = false
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ripple = false

    var body: some View {
        ZStack {
            if active && !reduceMotion {
                Circle()
                    .fill(color.opacity(ripple ? 0 : 0.45))
                    .frame(width: size, height: size)
                    .scaleEffect(ripple ? 2.5 : 1.0)
                    .onAppear {
                        ripple = false
                        withAnimation(.easeOut(duration: 1.5).repeatForever(autoreverses: false)) {
                            ripple = true
                        }
                    }
                    .onDisappear { ripple = false }
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.2, height: size * 2.2)
    }
}

/// 迷你旋转光弧加载指示器，替代生硬的系统小菊花，适用于按钮内与轻量行内提示。
struct MKOrbitSpinner: View {
    var color: Color = MKTheme.brand
    var size: CGFloat = 16
    var lineWidth: CGFloat = 2.2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0.08, to: 0.72)
                .stroke(
                    AngularGradient(
                        gradient: Gradient(colors: [color.opacity(0.05), color]),
                        center: .center,
                        startAngle: .degrees(30),
                        endAngle: .degrees(260)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(reduceMotion ? 0 : angle))
        }
        .frame(width: size, height: size)
        .onAppear {
            guard !reduceMotion else { return }
            angle = 0
            withAnimation(.linear(duration: 0.95).repeatForever(autoreverses: false)) {
                angle = 360
            }
        }
        .onDisappear { angle = 0 }
    }
}

/// 归航轨道光环徽章：中心为语义图标，外圈为平滑流光扫描弧与柔和呼吸光晕。
struct MKRadarRing: View {
    let systemImage: String
    var tint: Color = MKTheme.brand
    var active: Bool = true
    var size: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation: Double = 0
    @State private var pulse = false

    var body: some View {
        ZStack {
            if active && !reduceMotion {
                Circle()
                    .fill(tint.opacity(pulse ? 0.03 : 0.16))
                    .frame(width: size, height: size)
                    .scaleEffect(pulse ? 1.24 : 0.96)
            }
            Circle()
                .fill(tint.opacity(0.12))
                .frame(width: size, height: size)
            Circle()
                .stroke(tint.opacity(0.18), lineWidth: 2)
                .frame(width: size, height: size)
            if active {
                Circle()
                    .trim(from: 0.05, to: 0.68)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [tint.opacity(0.0), tint.opacity(0.55), tint]),
                            center: .center,
                            startAngle: .degrees(18),
                            endAngle: .degrees(250)
                        ),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                    )
                    .frame(width: size, height: size)
                    .rotationEffect(.degrees(reduceMotion ? 0 : rotation))
            }
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .onAppear { startAnimations() }
        .onChange(of: active) { _, _ in startAnimations() }
    }

    private func startAnimations() {
        guard active, !reduceMotion else {
            rotation = 0
            pulse = false
            return
        }
        rotation = 0
        pulse = false
        withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
            rotation = 360
        }
        withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}

/// 超细流光扫描进度条，优雅呈现不确定等待时长（如等待 Mac 重启与上线）。
struct MKShimmerProgressBar: View {
    var tint: Color = MKTheme.brand
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offsetRatio: CGFloat = -0.45

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let highlightWidth = max(width * 0.36, 48)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.14))
                if reduceMotion {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.55))
                        .frame(width: highlightWidth)
                        .frame(maxWidth: .infinity)
                } else {
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.05), tint, tint.opacity(0.05)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: highlightWidth)
                        .offset(x: offsetRatio * width)
                        .onAppear {
                            offsetRatio = -0.42
                            withAnimation(.easeInOut(duration: 1.55).repeatForever(autoreverses: false)) {
                                offsetRatio = 1.06
                            }
                        }
                        .onDisappear { offsetRatio = -0.42 }
                }
            }
            .clipShape(Capsule(style: .continuous))
        }
        .frame(height: 4)
    }
}

/// 状态胶囊徽章，支持在浅色表面或深色设备舱内呈现。
struct StatusPill: View {
    let title: String
    var systemImage: String? = nil
    let tone: MKStatusTone
    var onDark: Bool = false
    var pulsing: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                if pulsing {
                    MKOrbitSpinner(color: onDark ? .white : tone.foreground, size: 12, lineWidth: 1.8)
                } else {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.semibold))
                }
            } else {
                MKBeaconDot(color: dotColor, active: pulsing, size: 7)
                    .frame(width: 11, height: 11)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(onDark ? .white : tone.foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .modifier(StatusPillChrome(onDark: onDark, background: tone.background))
    }

    private var dotColor: Color {
        if onDark {
            switch tone {
            case .online: return Color(red: 0.35, green: 0.92, blue: 0.58)
            case .warning: return Color(red: 1.0, green: 0.78, blue: 0.32)
            case .danger: return Color(red: 1.0, green: 0.46, blue: 0.44)
            case .active: return Color(red: 0.45, green: 0.90, blue: 0.94)
            case .neutral: return .white.opacity(0.75)
            }
        }
        return tone.foreground
    }
}

private struct StatusPillChrome: ViewModifier {
    let onDark: Bool
    let background: Color

    func body(content: Content) -> some View {
        if onDark {
            content.mkHeroGlassCapsule(interactive: false)
        } else {
            content.background(Capsule(style: .continuous).fill(background))
        }
    }
}

/// 统一高权重主按钮，支持品牌青与危险红两种语义及内置加载态；在 iOS/macOS 26+ 自动启用原生 Liquid Glass。
struct PrimaryActionButton: View {
    let title: String
    var systemImage: String? = nil
    var role: ButtonRole? = nil
    var tint: Color = MKTheme.brand
    var loading: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 8) {
                if loading {
                    MKOrbitSpinner(color: .white, size: 16, lineWidth: 2)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                }
                Text(title)
                    .font(.body.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .mkGlassButtonStyle(prominent: true, tint: role == .destructive ? .red : tint)
        .controlSize(.large)
        .disabled(disabled || loading)
    }
}

/// 首页底部轻量快捷操作磁贴（26/27 系统启用可交互液态玻璃与按压光晕）。
struct QuickTileButton: View {
    let title: String
    let systemImage: String
    var highlight: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 6)
            .foregroundStyle(
                disabled ? Color.secondary.opacity(0.55) : (highlight ? MKTheme.brand : Color.primary)
            )
            .mkControlGlass(
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                tint: highlight && !disabled ? MKTheme.brand.opacity(0.20) : nil,
                interactive: !disabled,
                fallbackFill: highlight && !disabled ? MKTheme.brand.opacity(0.12) : MKTheme.surface,
                fallbackStroke: highlight && !disabled ? MKTheme.brand.opacity(0.32) : MKTheme.border
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

/// 一键复制按钮，复制后给出短暂成功状态反馈。
struct CopyButton: View {
    let text: String
    var title: String = "复制"
    var compact: Bool = false
    @State private var copied = false

    var body: some View {
        Button {
            MKClipboard.copy(text)
            withAnimation(.snappy(duration: 0.2)) { copied = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.snappy(duration: 0.2)) { copied = false }
            }
        } label: {
            if compact {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(copied ? .green : .secondary)
                    .frame(width: 28, height: 28)
                    .mkControlGlass(
                        in: Circle(),
                        tint: copied ? .green.opacity(0.22) : nil,
                        interactive: true,
                        fallbackFill: .primary.opacity(0.06),
                        fallbackStroke: .clear
                    )
            } else {
                Label(copied ? "已复制" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(copied ? .green : MKTheme.brand)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .mkControlGlass(
                        in: Capsule(style: .continuous),
                        tint: (copied ? Color.green : MKTheme.brand).opacity(0.18),
                        interactive: true,
                        fallbackFill: (copied ? Color.green : MKTheme.brand).opacity(0.12),
                        fallbackStroke: .clear
                    )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "已复制" : title)
        #if os(iOS)
            .sensoryFeedback(.impact(weight: .light), trigger: copied)
        #endif
    }
}

/// 终端只读命令展示条（附带一键复制）。
struct CommandSnippet: View {
    let command: String

    var body: some View {
        HStack(spacing: 10) {
            Text(command)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            CopyButton(text: command, compact: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 高清晰度二维码渲染组件。
struct QRCodeView: View {
    let payload: String
    var size: CGFloat = 220

    private var cgImage: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    var body: some View {
        Group {
            if let cgImage {
                Image(decorative: cgImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .padding(18)
                    .background(.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.black.opacity(0.08), lineWidth: 1)
                    )
                    .privacySensitive()
            } else {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(MKTheme.subtleFill)
                    .frame(width: size + 36, height: size + 36)
                    .overlay {
                        Text("无法生成二维码").font(.caption).foregroundStyle(.secondary)
                    }
            }
        }
    }
}

/// 仅展示公开 Ed25519 公钥的配对二维码弹窗（方便 iPhone 扫码填入）。
struct KeyQRCard: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let subtitle: String
    let publicKey: String

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                QRCodeView(payload: publicKey, size: 210)
                VStack(spacing: 6) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Text(publicKey)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                HStack(spacing: 12) {
                    CopyButton(text: publicKey, title: "复制公钥")
                    ShareLink(item: publicKey) {
                        Label("分享公钥", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(MKTheme.subtleFill, in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(24)
            .frame(maxWidth: 380)
            .navigationTitle("配对公钥")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 360, minHeight: 430)
        #endif
    }
}

/// 辅助截断展示长公钥（保留首尾便于人工核对）。
func shortKeyPreview(_ key: String) -> String {
    guard key.count > 18 else { return key }
    return "\(key.prefix(10))…\(key.suffix(8))"
}

#if os(macOS)
    /// 扫描本机可用私网/组网 IPv4 地址，供接收端配置一键点选（仍保留手动输入）。
    enum LocalNetworkInterfaces {
        // 按系统服务与当前接口的对应关系标注网络，不凭 100.x 或 utun 编号猜测 VPN。
        private static func serviceNames() -> [String: String] {
            guard let store = SCDynamicStoreCreate(nil, "MiniKey" as CFString, nil, nil),
                let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String]
            else { return [:] }
            var names = [String: String]()
            for key in keys {
                let setup = key.replacingOccurrences(of: "State:", with: "Setup:").dropLast(5)
                guard let state = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                    let iface = state["InterfaceName"] as? String,
                    let service = SCDynamicStoreCopyValue(store, String(setup) as CFString) as? [String: Any],
                    let name = service["UserDefinedName"] as? String, !name.isEmpty
                else { continue }
                names[iface] = name
            }
            return names
        }

        static func activePrivateIPv4() -> [LocalInterfaceAddress] {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0, let first = list else { return [] }
            defer { freeifaddrs(first) }
            let names = serviceNames()
            var found = [LocalInterfaceAddress]()
            var seen = Set<String>()
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let current = ptr {
                let flags = Int32(current.pointee.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                let isLoopback = (flags & IFF_LOOPBACK) != 0
                if isUp, !isLoopback, let addr = current.pointee.ifa_addr,
                    addr.pointee.sa_family == UInt8(AF_INET)
                {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let ok = getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &host,
                        socklen_t(host.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if ok == 0 {
                        let ip = String(
                            decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                            as: UTF8.self
                        )
                        let iface = String(cString: current.pointee.ifa_name)
                        if !seen.contains(ip), !ip.hasPrefix("169.254."), MKLocalInterface(ip) == 1 {
                            seen.insert(ip)
                            found.append(LocalInterfaceAddress(iface: iface, ip: ip, network: names[iface]))
                        }
                    }
                }
                ptr = current.pointee.ifa_next
            }
            return found.sorted { a, b in
                let aPrimary = a.iface == "en0" ? 0 : (a.iface.hasPrefix("en") ? 1 : 2)
                let bPrimary = b.iface == "en0" ? 0 : (b.iface.hasPrefix("en") ? 1 : 2)
                if aPrimary != bPrimary { return aPrimary < bPrimary }
                return a.iface < b.iface
            }
        }
    }
#endif
