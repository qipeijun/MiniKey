import SwiftUI
import WidgetKit

struct Entry: TimelineEntry { let date = Date() }

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry() }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry())
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry()], policy: .never))
    }
}

struct QuickActions: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                HStack(spacing: 6) {
                    Image(systemName: "macmini.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("归航")
                        .font(.subheadline.weight(.bold))
                }
                Spacer()
                if family != .systemSmall {
                    Text("MINIKEY")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(1.4)
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            Spacer(minLength: 0)

            if family == .systemSmall {
                VStack(alignment: .leading, spacing: 6) {
                    Text("解锁或重启")
                        .font(.headline)
                    Label("点按后确认", systemImage: "faceid")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .modifier(WidgetGlassChrome(shape: Capsule(style: .continuous)))
                }
            } else {
                HStack(spacing: 8) {
                    action("unlock", "解锁", "lock.open.fill")
                    action("status", "状态", "display")
                    action("devices", "设备", "macmini.fill")
                }
            }
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.15, blue: 0.21),
                    Color(red: 0.04, green: 0.36, blue: 0.40),
                ],
                startPoint: .bottomLeading,
                endPoint: .topTrailing
            )
        }
        .widgetURL(URL(string: "minikey://unlock"))
    }

    private func action(_ target: String, _ title: String, _ symbol: String) -> some View {
        Link(destination: URL(string: "minikey://" + target)!) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .modifier(WidgetGlassChrome(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
        }
    }
}

private struct WidgetGlassChrome<S: InsettableShape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.clear, in: shape)
        } else {
            content
                .background(.white.opacity(0.14), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.8))
        }
    }
}

@main
struct MiniKeyWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MiniKey.Actions", provider: Provider()) { _ in
            QuickActions()
        }
        .configurationDisplayName("归航 · 快捷操作")
        .description("打开归航，确认身份后连接或重启自己的 Mac。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
