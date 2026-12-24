import Foundation

protocol DictationAudio: AnyObject {
    func startDictationAudio(pid: pid_t)
    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?)
    func discardDictationTail()
    func stopDictationAudio(cancel: Bool, drained: @escaping @Sendable () -> Void)
}
extension VoiceBridgeApp: DictationAudio {}

protocol DictationControl {
    static func beginHold(id: UUID, pid: pid_t, device: String, changed: @escaping @Sendable (Bool) -> Void)
    static func endHold(id: UUID)
}
extension MacDictation: DictationControl {}

/// 与 VoiceButtonGate 共用 ATVV 串行队列。听写启动、音频排空可跨过实体键松开时刻。
/// 一次长按对应一个令牌。迟来的回调不能停止下一次听写或将旧语音送往新窗口。
final class DictationHold: VoiceHoldOutput, @unchecked Sendable {
    private struct Frame {
        let bytes: Data
        let sync: (predictor: Int16, stepIndex: Int)?
    }
    private final class Hold {
        let id = UUID()
        let pid: pid_t
        var frames: [Frame] = []
        var bytes = 0
        var released = false
        var ready = false
        var nextPrefix = false
        var waitingForDrain: UUID?
        var playing = false
        var draining = false
        init(_ pid: pid_t) { self.pid = pid }
    }

    private let queue: DispatchQueue
    private let output: DictationAudio
    private let device: String
    private let currentPID: () -> pid_t?
    private let control: DictationControl.Type
    private var hold: Hold?

    init(queue: DispatchQueue, output: DictationAudio, device: String, currentPID: @escaping () -> pid_t?,
         control: DictationControl.Type = MacDictation.self) {
        self.queue = queue
        self.output = output
        self.device = device
        self.currentPID = currentPID
        self.control = control
    }

    func startVoiceHold(pid: pid_t, bufferedMs: Int) {
        guard currentPID() == pid else { cancel(); return }
        let current = Hold(pid)
        if let old = hold {
            if old.pid != pid || !old.released {
                cancel()
            } else if old.draining {
                // 等上一段声音实际传完。直接重启 AudioBridge 会清空上一段的尾部。
                current.waitingForDrain = old.id
            } else {
                // 系统尚未就绪时紧接着录下一段，合并待播前缀。新蓝牙流重新同步解码器。
                old.released = false
                old.nextPrefix = true
                return
            }
        }
        hold = current
        let id = current.id
        control.beginHold(id: id, pid: pid, device: device) { [weak self] ready in
            self?.queue.async { [weak self] in self?.changed(id, ready: ready) }
        }
    }

    private func changed(_ id: UUID, ready: Bool) {
        guard let h = hold, h.id == id else { return }
        guard ready, currentPID() == h.pid else { cancel(); return }
        h.ready = true
        playIfReady(h)
    }

    private func playIfReady(_ h: Hold) {
        guard h.ready, h.waitingForDrain == nil, !h.playing, !h.draining else { return }
        guard currentPID() == h.pid else { cancel(); return }
        h.playing = true
        output.startDictationAudio(pid: h.pid)
        for frame in h.frames { output.atvvAudioFrame(frame.bytes, sync: frame.sync) }
        h.frames.removeAll()
        if h.released { drain(h) }
    }

    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        guard let h = hold, !h.released else { return }
        guard currentPID() == h.pid else { cancel(); return }
        let marker = sync ?? (h.nextPrefix ? (predictor: Int16(0), stepIndex: 0) : nil)
        h.nextPrefix = false
        if h.playing { output.atvvAudioFrame(frame, sync: marker); return }
        // 16 kHz ADPCM，保留开头和解码同步信息，最多四秒，仅驻留内存。
        guard h.bytes + frame.count <= 32_000, h.frames.count < 512 else { cancel(); return }
        h.frames.append(Frame(bytes: frame, sync: marker))
        h.bytes += frame.count
    }

    func atvvVoiceStopped() {
        guard let h = hold, !h.released else { return }
        h.released = true
        if h.playing { drain(h) }
    }

    private func drain(_ h: Hold) {
        h.playing = false
        h.draining = true
        let id = h.id
        output.stopDictationAudio(cancel: false) { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let current = self.hold else { return }
                if current.waitingForDrain == id {
                    current.waitingForDrain = nil
                    self.playIfReady(current)
                    return
                }
                guard current.id == id else { return }
                self.hold = nil
                self.control.endHold(id: id)
            }
        }
    }

    func cancel(pid: pid_t? = nil) {
        guard let h = hold, pid == nil || h.pid == pid else { return }
        hold = nil
        if h.playing { output.stopDictationAudio(cancel: true, drained: {}) }
        if h.draining || h.waitingForDrain != nil { output.discardDictationTail() }
        control.endHold(id: h.id)
    }
}
