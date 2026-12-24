import Foundation

/// 仍由 VoiceBridgeApp 完成解码、BlackHole、输入法和按键收尾。
/// 补送开头的帧时，留出相应的播放时间再松开触发键。
protocol VoiceStreamOutput: ATVVBridgeDelegate {
    func startVoiceHold(pid: pid_t, bufferedMs: Int)
}

/// 只用于 GUI。按键、定时器、焦点变化和蓝牙回调都在同一条 ATVV 串行队列上处理。
/// 两条通道没有共用的会话 ID。只有实体按键能判定短按，音频本身不能启动传音。
final class VoiceButtonGate: ATVVBridgeDelegate {
    static let bundleID = "com.openai.codex"
    static let dictation = Action.keyStroke(key: "d", mods: ["left_cmd", "left_shift"])
    static let macDictation = Action.system("mac_dictation")

    /// 场景优先。旧配置若把 Codex 快捷键留在全局，不向其他进程转发。
    static func tapAction(in config: MappingConfig, bundleID app: String?) -> Action? {
        let local = app.flatMap { config.profiles[$0]?["voice"]?.tap }
        if app == bundleID { return local ?? dictation }
        let action = local ?? config.profiles["global"]?["voice"]?.tap
        if case let .keyStroke(key, mods)? = action, key.lowercased() == "d" {
            let names = Set(mods.compactMap { $0.lowercased().split(separator: "_").last })
            if names == ["cmd", "shift"] { return nil }
        }
        return action
    }

    private enum Press {
        case idle, cancelled
        case pending(pid_t, UInt64)   // 按下时的前台进程和长按截止时刻
        case held(pid_t)
        var target: pid_t? {
            switch self {
            case .pending(let pid, _), .held(let pid): return pid
            default: return nil
            }
        }
    }
    private enum Stream { case idle, buffering, playing, discarded }
    private struct Frame {
        let data: Data
        let sync: (predictor: Int16, stepIndex: Int)?
    }

    private let output: VoiceStreamOutput
    private let currentPID: () -> pid_t?
    private let sendTap: (pid_t) -> Void
    private let now: () -> UInt64
    private var press = Press.idle
    private var stream = Stream.idle
    private var frames: [Frame] = []
    private var bufferedBytes = 0
    private var startedAt: UInt64 = 0
    private var stoppedEarly = false

    init(output: VoiceStreamOutput, currentPID: @escaping () -> pid_t?,
         now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         sendTap: @escaping (pid_t) -> Void) {
        self.output = output
        self.currentPID = currentPID
        self.now = now
        self.sendTap = sendTap
    }

    /// 返回需要安排的长按时刻。重复 down 不刷新时钟，重复 up 不产生动作。
    func button(_ event: ButtonEvent, expectedPID: pid_t?, holdMs: Int, enabled: Bool) -> UInt64? {
        guard event.key == .voice else { return nil }
        if !event.isDown {
            defer { press = .idle }
            guard let pid = press.target else { return nil }
            guard enabled, expectedPID == pid, currentPID() == pid else {
                cancel()
                return nil
            }
            if case .pending(_, let deadline) = press {
                if event.timeNs < deadline {
                    discard()
                    sendTap(pid)
                    return nil
                }
                // 主线程即使晚调度了定时器，恰在阈值松开也算长按。
                hold(deadline)
            }
            discard()
            return nil
        }

        guard case .idle = press else { return nil }
        // 只认紧邻本次按下的抢先 START，不能把未结束的旧会话接到新按键上。
        if stream == .buffering, event.timeNs > startedAt,
           event.timeNs - startedAt > 200_000_000 { discard() }
        guard enabled, let pid = expectedPID, currentPID() == pid, stream != .playing else {
            cancel()
            return nil
        }
        let delay = UInt64(max(1, min(holdMs, 3_000))) * 1_000_000
        let deadline = event.timeNs + delay
        press = .pending(pid, deadline)
        return deadline
    }

    func hold(_ deadline: UInt64) {
        guard case .pending(let pid, let expected) = press, deadline == expected else { return }
        guard currentPID() == pid else { cancel(); return }
        press = .held(pid)
        if stream == .buffering, !frames.isEmpty { play(pid: pid) }
    }

    /// 切走再切回也不能复活一次按压；先等原来的 up。
    func cancel() {
        press = .cancelled
        discard()
    }

    func focusLost(pid: pid_t? = nil) {
        if let target = press.target {
            if pid == nil || pid == target { cancel() }
        } else if stream == .buffering { discard() }
    }

    /// 设备移除/睡眠后可能永远没有 up，下次 down 从头开始。
    func reset() {
        discard()
        press = .idle
        stream = .idle
    }

    func atvvLog(_ message: String) { output.atvvLog(message) }
    func atvvConnected(deviceName: String) { output.atvvConnected(deviceName: deviceName) }
    func atvvDisconnected(error: String?) {
        reset()
        output.atvvDisconnected(error: error)
    }

    func atvvVoiceStarted() {
        // 重复 START 不应二次按下，也不能覆盖已锁存的麦克风/触发键。
        guard stream != .playing else { return }
        if stream == .buffering, press.target != nil, !stoppedEarly { return }
        clearFrames()
        startedAt = now()
        stream = .buffering
        // 即使在其他 App 里，提前到达的蓝牙音频也不能自行触发右 Option。
        if case .cancelled = press { discard() }
    }

    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        guard !frame.isEmpty else { return }
        switch stream {
        case .idle, .discarded: return
        case .playing: output.atvvAudioFrame(frame, sync: sync)
        case .buffering:
            // ADPCM 16 kHz，每毫秒 8 字节。丢失 HID 时也不能无限缓存。
            guard !stoppedEarly, bufferedBytes + frame.count <= 32_000, frames.count < 512 else {
                if !stoppedEarly { discard() }
                return
            }
            frames.append(Frame(data: frame, sync: sync))
            bufferedBytes += frame.count
            if case .held(let pid) = press {
                guard currentPID() == pid else { cancel(); return }
                play(pid: pid)
            }
        }
    }

    func atvvVoiceStopped() {
        // BLE STOP 与 HID up 的到达顺序不固定，保留已按下且未决断的前缀。
        if stream == .buffering, case .pending = press, !frames.isEmpty {
            stoppedEarly = true
            return
        }
        if stream == .playing, case .held = press { press = .cancelled }
        discard()
        stream = .idle
    }

    private func play(pid: pid_t) {
        stream = .playing
        output.startVoiceHold(pid: pid, bufferedMs: (bufferedBytes + 7) / 8)
        for frame in frames { output.atvvAudioFrame(frame.data, sync: frame.sync) }
        let ended = stoppedEarly
        clearFrames()
        if ended { atvvVoiceStopped() }
    }

    private func clearFrames() {
        frames.removeAll(keepingCapacity: true)
        bufferedBytes = 0
        stoppedEarly = false
    }

    private func discard() {
        if stream == .playing { output.atvvVoiceStopped() }
        clearFrames()
        stream = .discarded
    }
}
