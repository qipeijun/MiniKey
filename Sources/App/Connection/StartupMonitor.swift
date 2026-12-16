import Foundation
import Observation

@MainActor @Observable final class StartupMonitor {
    private(set) var status = ""
    private(set) var running = false
    @ObservationIgnored private var task: Task<Void, Never>?
    private let screen: (String) async -> Bool
    private let pause: () async -> Void

    init(
        screen: @escaping (String) async -> Bool,
        pause: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(4)) }
    ) {
        self.screen = screen
        self.pause = pause
    }
    func stop(clear: Bool = false) {
        task?.cancel()
        task = nil
        if running { status = "已停止检查。" }
        if clear { status = "" }
        running = false
    }
    func start(_ d: Device, repeating: Bool) {
        stop(clear: true)
        guard d.watch, d.identityBlocked != true else { return }
        running = true
        let count = repeating ? 10 : 1
        task = Task {
            for i in 1...count {
                guard !Task.isCancelled else { return }
                status = "等待屏幕共享响应  \(i) / \(count)"
                let ready = await screen(d.endpoint)
                guard !Task.isCancelled else { return }
                let time = Date.now.formatted(date: .omitted, time: .standard)
                if ready || i == count {
                    status = ready ? "屏幕共享已响应 · \(time)" : "未收到屏幕共享响应 · \(time)。请检查启动进度和共享设置。"
                    running = false
                    return
                }
                await pause()
            }
        }
    }
}
