import Foundation
import CoreAudio

/// 菜单命令成功后，只在本来没有系统听写输入、随后确实开始取音时允许结束。
/// 计时仅用于限制启动等待，不能靠上一次短按或经过的秒数判断正在听写。
struct DictationSession {
    enum Decision: Equatable { case start, finish, wait }
    enum Phase: Equatable {
        case idle
        case starting(until: UInt64, stopRequested: Bool)
        case active
        case stopping(until: UInt64)
    }
    private(set) var pid: pid_t?
    private(set) var phase = Phase.idle

    mutating func reset() { pid = nil; phase = .idle }

    mutating func started(pid: pid_t, wasListening: Bool?, at now: UInt64) {
        reset()
        guard wasListening == false else { return }
        self.pid = pid
        phase = .starting(until: now + 2_500_000_000, stopRequested: false)
    }

    /// 前台菜单明确为「停止听写」时可复用从系统菜单手动启动的听写。
    mutating func adopt(pid: pid_t) {
        self.pid = pid
        phase = .active
    }

    /// 在单一会话中轮询。系统自动结束、用户手动取消和焦点变化均作废本次会话。
    mutating func update(front: pid_t?, listening: Bool?, at now: UInt64, tap: Bool) -> Decision {
        guard let pid, front == pid, let listening else {
            reset()
            return tap ? .start : .wait
        }
        switch phase {
        case .idle: break
        case .starting(let until, let requested):
            if now >= until { reset(); break }
            if !listening {
                if tap { phase = .starting(until: until, stopRequested: true) }
                return .wait
            }
            phase = .active
            if tap || requested { return finish(at: now) }
            return .wait
        case .active:
            if !listening { reset(); break }
            return tap ? finish(at: now) : .wait
        case .stopping(let until):
            if !listening { reset(); break }
            // 只响应一次实体轻点，系统尚在收尾时不连续注入 Esc。
            if now >= until { phase = .active; return tap ? finish(at: now) : .wait }
            return .wait
        }
        return tap ? .start : .wait
    }

    private mutating func finish(at now: UInt64) -> Decision {
        phase = .stopping(until: now + 800_000_000)
        return .finish
    }
}

/// 仅查询 Core Audio 的进程输入运行标记。无音频回调，不读取音频或文本。
enum SystemSpeechInput {
    private static func property(_ key: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    struct Status {
        var running = false
        var devices = Set<AudioObjectID>()
    }

    static func running() -> Bool? { status()?.running }

    /// 仅获取系统语音服务打开的输入设备标识，不拉取样本。
    static func status() -> Status? {
        guard #available(macOS 14.2, *) else { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = property(kAudioHardwarePropertyProcessObjectList)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        var clients = [AudioObjectID](repeating: 0, count: Int(bytes) / stride)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &bytes, &clients) == noErr else { return nil }
        var input = property(kAudioProcessPropertyIsRunningInput)
        var bundle = property(kAudioProcessPropertyBundleID)
        var result = Status()
        var devices = property(kAudioProcessPropertyDevices)
        devices.mScope = kAudioObjectPropertyScopeInput
        for id in clients.prefix(Int(bytes) / stride) {
            var active: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &input, 0, nil, &size, &active) == noErr, active != 0 else { continue }
            var name: Unmanaged<CFString>?
            size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &bundle, 0, nil, &size, &name) == noErr,
                  let name else { continue }
            let identifier = name.takeRetainedValue() as String
            guard identifier == "com.apple.CoreSpeech" || identifier == "com.apple.inputmethod.ironwood" else { continue }
            result.running = true
            var length: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &devices, 0, nil, &length) == noErr, length >= stride else { continue }
            var ids = [AudioObjectID](repeating: 0, count: Int(length) / stride)
            if AudioObjectGetPropertyData(id, &devices, 0, nil, &length, &ids) == noErr {
                result.devices.formUnion(ids.prefix(Int(length) / stride).filter { $0 != 0 })
            }
        }
        return result
    }
}
