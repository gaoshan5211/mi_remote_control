import Foundation
import CoreGraphics

/// 仅读取事件对象，所有语音帧均止于替身。不会向系统发送按键、连接蓝牙或使用任何声卡。
private final class VoiceProbe: VoiceStreamOutput {
    var pid: pid_t? = 73
    var now: UInt64 = 0
    var events: [String] = []
    var taps: [pid_t] = []
    lazy var gate = VoiceButtonGate(output: self, currentPID: { [unowned self] in self.pid },
                                  now: { [unowned self] in self.now }) { [unowned self] pid in
        self.taps.append(pid)
    }

    @discardableResult func key(_ down: Bool, _ ms: UInt64, hold: Int = 350, enabled: Bool = true) -> UInt64? {
        now = ms * 1_000_000
        return gate.button(ButtonEvent(key: .voice, isDown: down, timeNs: now),
                           expectedPID: pid, holdMs: hold, enabled: enabled)
    }
    func frame(_ value: UInt8 = 1) {
        gate.atvvAudioFrame(Data(repeating: value, count: 120), sync: (Int16(value) * 2, Int(value) + 1))
    }
    func start() { gate.atvvVoiceStarted() }
    func stop() { gate.atvvVoiceStopped() }
    func startVoiceHold(pid: pid_t, bufferedMs: Int) { events.append("hold \(pid) \(bufferedMs)") }
    func atvvVoiceStarted() { events.append("normal") }
    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        events.append("\(frame.first ?? 0)/\(sync?.predictor ?? 0)/\(sync?.stepIndex ?? 0)")
    }
    func atvvVoiceStopped() { events.append("stop") }
    func atvvLog(_ message: String) {}
    func atvvConnected(deviceName: String) {}
    func atvvDisconnected(error: String?) {}
}

enum VoiceButtonSelfTest {
    static func run(_ check: (Bool, String) -> Void) {
        HoldProbe.run(check)
        do {
            let p = VoiceProbe()
            let t = p.key(true, 10)!
            check(p.taps.isEmpty && p.events.isEmpty, "按下无动作")
            p.key(false, 80); p.key(false, 85); p.gate.hold(t)
            check(p.taps == [73] && p.events.isEmpty, "没有音频的短按只在松开派发一次")
        }
        do {
            let p = VoiceProbe()
            p.start(); p.frame()
            let t = p.key(true, 6)!
            p.frame(2); p.key(true, 140); p.key(false, 355); p.frame(); p.stop()
            p.gate.hold(t); p.start(); p.frame(); p.stop()
            check(p.events.isEmpty && p.taps == [73], "音频先到、重复 down、349ms 松开和晚到的整段流")
        }
        do {
            let p = VoiceProbe()
            p.key(true, 0); p.start(); p.frame(); p.key(false, 120); p.pid = nil
            p.gate.focusLost(); p.frame(); p.stop(); p.start(); p.frame(); p.stop()
            check(p.taps == [73] && p.events.isEmpty, "短按后切前台，尾帧不能触发其他 App")
            p.pid = 88; p.start(); p.frame(); p.key(true, 140); p.key(false, 160); p.stop()
            check(p.taps == [73, 88] && p.events.isEmpty, "其他 App 的短按也必须在松开后单独触发")
        }
        do {
            let p = VoiceProbe()
            p.start(); p.frame()
            let t = p.key(true, 6)!
            p.start(); p.frame(2); p.key(true, 285)
            check(t == 356_000_000 && p.events.isEmpty, "首帧和同步信息等待长按")
            p.gate.hold(t); p.gate.hold(t); p.start(); p.frame(3)
            p.key(false, 2806); p.frame(4); p.stop(); p.stop()
            check(p.taps.isEmpty && p.events == ["hold 73 30","1/2/2","2/4/3","3/6/4","stop"],
                  "2.8 秒长按只开闭一次，前缀和后续帧顺序正确")
        }
        do {
            let p = VoiceProbe()
            p.key(true, 0); p.start(); p.frame(); p.stop(); p.key(false, 350)
            check(p.taps.isEmpty && p.events == ["hold 73 15","1/2/2","stop"],
                  "350ms 边界按长按处理，STOP 早于 up，定时器尚未执行")
        }
        do {
            let p = VoiceProbe()
            let t = p.key(true, 0)!
            p.gate.hold(t); p.start()
            check(p.taps.isEmpty && p.events.isEmpty, "超时后仍须真实首帧")
            p.frame(); p.stop(); p.start(); p.frame(); p.stop(); p.key(false, 840)
            check(p.taps.isEmpty && p.events == ["hold 73 15","1/2/2","stop"], "流结束前后均不重触发")
            p.key(true, 900); p.key(false, 1400); p.start(); p.frame(); p.stop()
            check(p.taps.isEmpty && p.events.count == 3, "没有音频的长按不产生按键")
        }
        do {
            let p = VoiceProbe()
            let a = p.key(true, 1)!
            p.start(); p.frame(); p.stop(); p.key(false, 45)
            let b = p.key(true, 80, hold: 500)!
            p.start(); p.frame(); p.gate.hold(a); p.key(false, 550); p.gate.hold(b)
            check(p.taps == [73,73] && p.events.isEmpty, "连按两次各派发一次，旧定时器无效，阈值可调整")
        }
        do {
            let p = VoiceProbe()
            let t = p.key(true, 0)!
            p.start(); p.frame(); p.pid = nil; p.gate.focusLost()
            p.pid = 73; p.key(true, 50); p.gate.hold(t); p.key(false, 100)
            p.key(true, 200); p.pid = 77; p.key(false, 230)
            check(p.taps.isEmpty && p.events.isEmpty, "前台切走切回及进程变化均取消")
            p.key(true, 300, enabled: false); p.start(); p.frame(); p.key(false, 350)
            check(p.taps.isEmpty && p.events.isEmpty, "暂停或浮层捕获不触发")
        }
        do {
            let p = VoiceProbe()
            let a = p.key(true, 0)!
            p.start(); p.frame(); p.gate.reset(); p.key(false, 80)
            let b = p.key(true, 100)!
            p.start(); p.frame(2); p.gate.hold(a); p.gate.hold(b)
            p.gate.atvvDisconnected(error: nil); p.frame(); p.key(false, 550)
            p.gate.atvvConnected(deviceName: "test")
            p.key(true, 800); p.key(false, 820)
            check(p.events == ["hold 73 15","2/4/3","stop"] && p.taps == [73], "断连、丢 up、重连，旧帧和定时器已丢弃")
        }
        do {
            let p = VoiceProbe()
            let t = p.key(true, 0)!
            p.start(); p.frame(); p.gate.hold(t); p.gate.focusLost(); p.frame(); p.key(false, 450)
            check(p.events == ["hold 73 15","1/2/2","stop"] && p.taps.isEmpty, "长按切走对称收尾")
        }
        do {
            let p = VoiceProbe()
            p.pid = nil; p.start(); p.frame(); p.key(true, 12); p.key(false, 43); p.frame(2); p.stop()
            p.start(); p.frame(3); p.stop()
            check(p.events.isEmpty && p.taps.isEmpty, "没有有效前台或按键时不能自行启动传音")
        }
        do {
            let p = VoiceProbe()
            p.pid = 88
            p.key(true, 0); p.start(); p.frame(); p.key(false, 50); p.frame(2); p.stop()
            let t = p.key(true, 85)!
            p.gate.focusLost(pid: 73)
            p.start(); p.frame(3); p.gate.hold(t); p.key(false, 2000); p.stop()
            check(p.taps == [88] && p.events == ["hold 88 15","3/6/4","stop"],
                  "其他 App 先短按再长按，只传第二次的音频")
        }
        do {
            var cfg = defaultConfig()
            func mac(_ app: String?) -> Bool { VoiceButtonGate.usesMacHold(in: cfg, bundleID: app) }
            check(!mac("com.openai.codex") && !mac("com.miremote.controller") && !mac(nil), "Codex、自身和无前台时不启动 Mac 长按听写")
            check(["com.anthropic.claudefordesktop", "dev.zed.Zed", "com.tencent.xinWeChat", "com.tencent.WeWorkMac",
                   "com.microsoft.VSCode", "com.microsoft.visual-studio", "other"].allSatisfy { mac($0) },
                  "其他应用默认使用按住听写")
            cfg.profiles["global"]?["voice"]?.hold = .voice
            check(!mac("other"), "全局可切回语音设置")
            cfg.profiles["other"] = ["voice": KeyBinding(hold: VoiceButtonGate.macDictation)]
            check(mac("other") && !mac("com.openai.codex"), "按应用单独选择长按听写")
            cfg.profiles["global"]?["voice"]?.hold = nil
            cfg.profiles["other"]?["voice"]?.hold = .voice
            check(!mac("other") && mac("another"), "场景独立选择原语音行为")
            cfg.profiles["other"]?["voice"]?.hold = nil
            check(mac("other"), "清除独立设置后恢复全局")
            func tap(_ app: String?) -> Action? { VoiceButtonGate.tapAction(in: cfg, bundleID: app) }
            check(tap("com.openai.codex") == VoiceButtonGate.dictation, "Codex 独立的短按快捷键")
            check(tap("com.apple.TextEdit") == VoiceButtonGate.macDictation
                  && tap("com.apple.Safari") == VoiceButtonGate.macDictation && tap(nil) == VoiceButtonGate.macDictation,
                  "其他应用从全局继承 Mac 系统听写")
            check(ActionSummary.describe(VoiceButtonGate.macDictation) == "Mac 系统听写", "系统听写在动作菜单中显示名称")
            let encoded = try? JSONEncoder().encode(VoiceButtonGate.macDictation)
            check(encoded.flatMap { try? JSONDecoder().decode(Action.self, from: $0) } == VoiceButtonGate.macDictation,
                  "系统听写动作可保存并重载")
            cfg.profiles["global"]?["voice"]?.tap = .keyStroke(key: "d", mods: ["left_shift", "left_cmd"])
            check(tap("other") == nil && tap("com.openai.codex") == VoiceButtonGate.dictation,
                  "旧全局配置不会泄露 Codex 快捷键")
            cfg.profiles["other"] = ["voice": KeyBinding(tap: VoiceButtonGate.macDictation)]
            check(tap("other") == VoiceButtonGate.macDictation, "独立场景可覆盖全局短按")
            check(MacDictation.matches(identifier: "startDictation:", title: nil)
                  && MacDictation.matches(identifier: "stopDictation:", title: nil),
                  "识别 AppKit 系统听写命令")
            check(MacDictation.matches(identifier: nil, title: "开始听写…")
                  && MacDictation.matches(identifier: nil, title: "Start Dictation...")
                  && MacDictation.matches(identifier: nil, title: "開始聽寫"),
                  "支持中文及英文的编辑菜单")
            check(!MacDictation.matches(identifier: "paste:", title: "粘贴")
                  && !MacDictation.matches(identifier: nil, title: "听写设置…")
                  && !MacDictation.matches(identifier: nil, title: "Start Dictation Service"),
                  "排除相似菜单、设置和其他编辑命令")
            var attempts = 0
            let ok = MacDictation.invoke(pid: 42, valid: { false }, press: { _ in
                attempts += 1
                return .success
            })
            check(!ok && attempts == 0, "失去前台后不再执行菜单命令")
        }
        do {
            var s = DictationSession()
            func update(_ listening: Bool?, _ ms: UInt64, tap: Bool = false, pid: pid_t = 88) -> DictationSession.Decision {
                s.update(front: pid, listening: listening, at: ms * 1_000_000, tap: tap)
            }
            func start(_ prev: Bool? = false) { s.started(pid: 88, wasListening: prev, at: 0) }
            check(update(false, 0, tap: true) == .start, "第一下轻点开始")
            start()
            check(update(false, 100) == .wait && update(true, 300) == .wait && s.phase == .active,
                  "菜单启动期间等待系统确实进入听写")
            check(update(true, 120_000, tap: true) == .finish && update(true, 120_100, tap: true) == .wait,
                  "长时间听写后再次轻点结束，收尾不重复发送")
            check(update(false, 120_300) == .wait && update(false, 120_500, tap: true) == .start, "结束后可再次开始")
            start()
            _ = update(true, 300)
            check(update(false, 4000, tap: true) == .start && s.pid == nil, "已自动结束时重开，不盲发 Esc")
            start()
            _ = update(true, 300)
            _ = update(false, 500)
            check(update(true, 600, tap: true) == .start, "手动结束之后的其他语音输入不能复活本次会话")
            start()
            _ = update(true, 300)
            check(update(true, 600, tap: true, pid: 91) == .start && s.pid == nil, "切换进程不发送退出键")
            start()
            check(update(false, 80, tap: true) == .wait && update(true, 250) == .finish && update(true, 300) == .wait,
                  "快速连点只在实际启动后发一次结束命令")
            start()
            check(update(false, 3000, tap: true) == .start, "听写未能启动时允许重试")
            start(true)
            check(update(true, 1000, tap: true) == .start, "事先已有其他语音服务取音时不发 Esc")
            start()
            check(update(nil, 1000, tap: true) == .start, "系统状态不可读时不发 Esc")
            check(!MacDictation.isStop(identifier: "startDictation:", title: "开始听写…")
                  && MacDictation.isStop(identifier: "stopDictation:", title: nil)
                  && MacDictation.isStop(identifier: "startDictation:", title: "停止听写…")
                  && MacDictation.isStop(identifier: nil, title: "Stop Dictation"),
                  "区分启动和停止菜单，兼容只改变标题的应用")
            if let (down, up) = ActionRunner().makeKeyStroke(key: "escape", mods: []) {
                check(down.type == .keyDown && up.type == .keyUp &&
                    [down, up].allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 53 && $0.flags.isEmpty },
                    "结束只构造一对无修饰键的 Esc，无回车，不投递")
            } else { check(false, "构造结束听写按键") }
        }
        do {
            let p = VoiceProbe()
            p.start(); for _ in 0..<800 { p.frame() }
            let t = p.key(true, 5000)!
            p.gate.hold(t); p.key(false, 6000)
            check(p.events.isEmpty && p.taps.isEmpty, "无主音频有缓存上限，不转给后来的按键")
        }
        do {
            let k = KeyMapperApp(config: defaultConfig(), verbose: false)
            defer { k.invalidate() }
            let filter = IOHIDOnlyFilter(k)
            var ui = 0, voice = 0, mapped = 0
            filter.onVoiceButton = { _ in voice += 1 }
            filter.onRawButton = { _ in ui += 1 }
            k.onButtonEvent = { _ in mapped += 1 }
            for down in [true, false] {
                filter.hidButton(ButtonEvent(key: RemoteKey.usageMap[0x3E]!, isDown: down, timeNs: 1))
            }
            check(ui == 2 && voice == 2 && mapped == 0, "实体 F5 同时供高亮与语音使用，不进普通映射")
        }
        if case .keyStroke(let key, let mods) = VoiceButtonGate.dictation,
           let (down, up) = ActionRunner().makeKeyStroke(key: key, mods: mods) {
            let flags: CGEventFlags = [.maskCommand, .maskShift, CGEventFlags(rawValue: 0x0a)]
            check(down.type == .keyDown && up.type == .keyUp &&
                [down, up].allSatisfy { $0.flags == flags && $0.getIntegerValueField(.keyboardEventKeycode) == 2 },
                "听写事件为且仅为一对 ⌘⇧D，未投递")
        } else { check(false, "构造听写快捷键") }
    }
}

/// 用假听写控制器和内存计数器验证新长按路径。与系统菜单、声卡及真实按键隔离。
private final class HoldProbe: DictationControl, DictationAudio {
    nonisolated(unsafe) static var opens = [UUID]()
    nonisolated(unsafe) static var ends = [UUID]()
    nonisolated(unsafe) static var callbacks = [@Sendable (Bool) -> Void]()
    static func beginHold(id: UUID, pid: pid_t, device: String, changed: @escaping @Sendable (Bool) -> Void) {
        opens.append(id)
        callbacks.append(changed)
    }
    static func endHold(id: UUID) { ends.append(id) }
    var played = [UInt8]()
    var starts = 0, drops = 0
    var drains = [@Sendable () -> Void]()
    func startDictationAudio(pid: pid_t) { starts += 1 }
    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        played.append(frame.first ?? 0)
    }
    func discardDictationTail() { drops += 1 }
    func stopDictationAudio(cancel: Bool, drained: @escaping @Sendable () -> Void) {
        if cancel { drops += 1 } else { drains.append(drained) }
    }
    static func run(_ check: (Bool, String) -> Void) {
        defer { opens = []; ends = []; callbacks = [] }
        let q = DispatchQueue(label: "test.voice.hold")
        let fake = HoldProbe()
        let hold = DictationHold(queue: q, output: fake, device: "test", currentPID: { 73 }, control: HoldProbe.self)
        func start(_ n: UInt8) {
            hold.startVoiceHold(pid: 73, bufferedMs: 15)
            hold.atvvAudioFrame(Data(repeating: n, count: 120), sync: (1, 2))
        }
        q.sync {
            start(1)
            hold.atvvVoiceStopped()
            hold.atvvAudioFrame(Data([99]), sync: nil)
            check(opens.count == 1 && fake.played.isEmpty && ends.isEmpty, "松开时听写未就绪，等待首段声音")
            callbacks[0](true)
        }
        q.sync {
            check(fake.played == [1] && fake.drains.count == 1 && ends.isEmpty, "听写就绪后补开头，松手后的新帧不传")
            fake.drains.first?()
        }
        q.sync {
            check(ends == opens, "音频传完才结束听写")
            start(2)
            callbacks[1](true)
        }
        q.sync {
            hold.atvvVoiceStopped()
            start(3)
            callbacks[2](true)
        }
        q.sync {
            check(fake.played == [1, 2] && ends.count == 1, "连续长按先保留上一段结尾")
            fake.drains.last?()
        }
        q.sync {
            check(fake.played == [1, 2, 3] && ends.count == 1, "上一段完成不能提前关闭新会话")
            hold.atvvVoiceStopped()
            hold.cancel(pid: 73)
            fake.drains.last?()
            start(4)
            hold.cancel()
            callbacks.last?(true)
        }
        q.sync {
            check(fake.drops == 1 && ends == [opens[0], opens[2], opens[3]] && fake.played == [1, 2, 3],
                  "切走或取消后丢弃尾帧、忽略过期回调")
            start(5)
            callbacks.last?(false)
        }
        q.sync {
            check(fake.starts == 3 && ends.last == opens.last, "麦克风不匹配或菜单不可用时不送音")
        }
    }
}
