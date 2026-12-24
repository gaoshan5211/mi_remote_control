import AppKit
import ApplicationServices

/// 在前台应用直接调用 AppKit 的听写命令。只有核对本次活动会话后才让系统输入法处理 Esc。
/// 所有可变状态均由 queue 隔离。
enum MacDictation {
    private static let queue = DispatchQueue(label: "com.miremote.dictation-menu", qos: .userInitiated)
    private static let editNames: Set<String> = ["Edit", "编辑", "編輯", "編集", "Bearbeiten", "Édition", "Edición", "Modifica", "Editar", "편집"]

    static func matches(identifier: String?, title: String?) -> Bool {
        if identifier == "startDictation:" || isStop(identifier: identifier, title: title) { return true }
        guard let title else { return false }
        let plain = title.trimmingCharacters(in: CharacterSet(charactersIn: " .…"))
        return ["开始听写", "停止听写", "開始聽寫", "停止聽寫", "Start Dictation", "Stop Dictation"].contains(plain)
    }

    private static func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func children(_ item: AXUIElement) -> [AXUIElement] {
        attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    /// 仅查看菜单栏。既不读取输入框内容，也不展开「最近使用」等子菜单。
    static func command(pid: pid_t, valid: () -> Bool) -> AXUIElement? {
        guard valid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = attribute(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        for top in children(bar as! AXUIElement) {
            guard valid() else { return nil }
            guard let title = attribute(top, kAXTitleAttribute) as? String,
                  editNames.contains(title) else { continue }
            for menu in children(top) {
                for item in children(menu).reversed() {
                    guard valid() else { return nil }
                    let id = attribute(item, kAXIdentifierAttribute) as? String
                    guard matches(identifier: id, title: nil) ||
                            matches(identifier: nil, title: attribute(item, kAXTitleAttribute) as? String)
                    else { continue }
                    var owner: pid_t = 0
                    guard AXUIElementGetPid(item, &owner) == .success, owner == pid,
                          attribute(item, kAXEnabledAttribute) as? Bool == true else { return nil }
                    return item
                }
            }
        }
        return nil
    }

    /// 查找、执行前各检查一次。丢失焦点、菜单灰置或应用超时时不重试，以免重复切换。
    @discardableResult
    static func invoke(pid: pid_t, valid: () -> Bool, press: (AXUIElement) -> AXError) -> Bool {
        guard let item = command(pid: pid, valid: valid), valid() else { return false }
        AXUIElementSetMessagingTimeout(item, 0.45)
        return press(item) == .success
    }

    static func isStop(identifier: String?, title: String?) -> Bool {
        let plain = title?.trimmingCharacters(in: CharacterSet(charactersIn: " .…")) ?? ""
        return identifier == "stopDictation:" || ["停止听写", "结束听写", "停止聽寫", "結束聽寫", "Stop Dictation"].contains(plain)
    }

    private static func stopItem(_ item: AXUIElement) -> Bool {
        isStop(identifier: attribute(item, kAXIdentifierAttribute) as? String,
               title: attribute(item, kAXTitleAttribute) as? String)
    }

    private static func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.18)
        guard let ref = attribute(app, kAXFocusedWindowAttribute),
              CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func frontPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    private final class State: @unchecked Sendable {
        var session = DictationSession()
        var window: AXUIElement?
        var generation = 0
        struct Hold {
            let id: UUID
            let device: UInt32
            let changed: @Sendable (Bool) -> Void
            var ready = false
            var deviceDeadline: UInt64?
        }
        var hold: Hold?
        // 仅以明确的「停止听写」接管手动开启的会话，不向这种会话发送 Esc。
        var menuOnly = false

        func detach() {
            let old = hold
            hold = nil
            old?.changed(false)
        }

        func clear() {
            detach()
            menuOnly = false
            generation &+= 1
            session.reset()
            window = nil
        }

        func validTarget(_ pid: pid_t) -> Bool {
            guard frontPID() == pid, session.pid == pid else { return false }
            if let window {
                guard let current = focusedWindow(pid), CFEqual(current, window) else { return false }
            }
            return true
        }

        func monitor(_ token: Int) {
            let interval = hold == nil ? 130 : (hold?.ready == true ? 95 : 32)
            queue.asyncAfter(deadline: .now() + .milliseconds(interval)) { [self] in
                guard token == generation, let pid = session.pid else { return }
                if hold != nil, !validTarget(pid) { clear(); return }
                let input = SystemSpeechInput.status()
                let action = session.update(front: frontPID(), listening: input?.running,
                                            at: DispatchTime.now().uptimeNanoseconds, tap: false)
                if action == .finish { finish(pid: pid, valid: { frontPID() == pid }) }
                if session.phase == .active, let input { checkDevice(input) }
                if token == generation && session.pid != nil { monitor(token) }
                else if token == generation { clear() }
            }
        }

        func checkDevice(_ input: SystemSpeechInput.Status) {
            guard var h = hold, input.running else { return }
            if input.devices == [h.device] {
                if !h.ready {
                    h.ready = true
                    hold = h
                    h.changed(true)
                    log("长按听写已就绪，输入设备匹配")
                }
                return
            }
            // 系统可能先报告进程取音，再公布设备。若明确使用了其它麦克风，立即停止。
            let now = DispatchTime.now().uptimeNanoseconds
            if !h.ready, input.devices.isEmpty {
                if h.deviceDeadline == nil { h.deviceDeadline = now + 450_000_000; hold = h }
                if now < (h.deviceDeadline ?? now) { return }
            }
            log("听写来源与遥控器输出不符，取消传音")
            endHold(h.id)
        }

        func beginHold(_ h: Hold, pid: pid_t, valid: () -> Bool) {
            guard valid(), let original = focusedWindow(pid), let input = SystemSpeechInput.status() else {
                h.changed(false)
                return
            }
            if session.pid != nil && !validTarget(pid) { clear() }
            if session.pid != nil {
                let action = session.update(front: pid, listening: input.running,
                                            at: DispatchTime.now().uptimeNanoseconds, tap: false)
                if action == .finish { finish(pid: pid, valid: valid); h.changed(false); return }
                if session.pid == nil { clear() }
            }
            switch session.phase {
            case .starting(_, true), .stopping:
                h.changed(false)
                return
            case .active, .starting:
                // 刚刚轻点开启或连续两段长按。不要再次触发开关。
                guard validTarget(pid) else { clear(); h.changed(false); return }
                detach()
                hold = h
                if session.phase == .active { checkDevice(input) }
                return
            case .idle: break
            }
            clear()
            guard let item = command(pid: pid, valid: valid), valid(),
                  let current = focusedWindow(pid), CFEqual(current, original) else {
                h.changed(false)
                return
            }
            if input.running {
                guard stopItem(item), input.devices == [h.device] else { h.changed(false); return }
                menuOnly = true
                session.adopt(pid: pid)
            } else {
                guard !stopItem(item), valid(), SystemSpeechInput.running() == false else { h.changed(false); return }
                AXUIElementSetMessagingTimeout(item, 0.45)
                guard valid(), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success,
                      frontPID() == pid else { h.changed(false); return }
                session.started(pid: pid, wasListening: false, at: DispatchTime.now().uptimeNanoseconds)
                log("长按已调用开始听写菜单")
            }
            window = original
            hold = h
            if session.phase == .active { checkDevice(input) }
            monitor(generation)
        }

        /// 长按结束只有停止语义，系统已自行结束时不能再按一次「开始听写」。
        func endHold(_ id: UUID) {
            guard hold?.id == id else { return }
            detach()
            guard let pid = session.pid, validTarget(pid) else { clear(); return }
            let listening = SystemSpeechInput.running()
            let decision = session.update(front: pid, listening: listening,
                                          at: DispatchTime.now().uptimeNanoseconds, tap: true)
            if decision == .finish { finish(pid: pid, valid: { frontPID() == pid }) }
            if session.pid == nil { clear() }
        }

        func finish(pid: pid_t, valid: () -> Bool) {
            guard valid(), validTarget(pid) else { clear(); return }
            if let item = command(pid: pid, valid: valid), stopItem(item) {
                guard valid(), validTarget(pid), SystemSpeechInput.running() == true else { clear(); return }
                AXUIElementSetMessagingTimeout(item, 0.45)
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                log("已调用停止听写菜单")
                return
            }
            // 听写由系统输入法消费。postToPid 会越过它并把 Esc 交给 Claude。
            // 复核本次会话、前台窗口与活跃输入，最后一刻才在系统层按下。
            guard !menuOnly, let (down, up) = ActionRunner().makeKeyStroke(key: "escape", mods: []),
                  valid(), validTarget(pid), SystemSpeechInput.running() == true,
                  frontPID() == pid, valid() else { clear(); return }
            down.post(tap: .cghidEventTap)
            // 在专用串行队列内模拟短促按键。无论收音或前台状态如何变化都配对松开。
            usleep(37_000)
            up.post(tap: .cghidEventTap)
            log("已向系统听写发送结束键")
        }

        func tap(pid: pid_t, valid: () -> Bool) {
            guard valid() else { return }
            if hold != nil, validTarget(pid) { return }
            if session.pid != nil, !validTarget(pid) { clear() }
            let listening = SystemSpeechInput.running()
            switch session.update(front: pid, listening: listening, at: DispatchTime.now().uptimeNanoseconds, tap: true) {
            case .wait: return
            case .finish: finish(pid: pid, valid: valid)
            case .start:
                clear()
                let original = focusedWindow(pid)
                var stopping = false
                let ok = invoke(pid: pid, valid: valid) { item in
                    stopping = stopItem(item)
                    guard valid() else { return .failure }
                    return AXUIElementPerformAction(item, kAXPressAction as CFString)
                }
                guard ok, !stopping, frontPID() == pid else { return }
                session.started(pid: pid, wasListening: listening, at: DispatchTime.now().uptimeNanoseconds)
                if session.pid != nil {
                    window = original
                    monitor(generation)
                }
                log("已调用前台应用的开始听写菜单")
            }
        }
    }
    private static let state = State()

    static func beginHold(id: UUID, pid: pid_t, device: String, changed: @escaping @Sendable (Bool) -> Void) {
        let deadline = DispatchTime.now() + .milliseconds(750)
        queue.async {
            guard pid > 0, pid != getpid(), frontPID() == pid, !device.isEmpty,
                  let target = DefaultInput.findInputDevice(named: device) else { changed(false); return }
            state.beginHold(State.Hold(id: id, device: target, changed: changed), pid: pid) {
                DispatchTime.now() < deadline && frontPID() == pid
            }
        }
    }

    static func endHold(id: UUID) {
        queue.async { state.endHold(id) }
    }

    static func reset(pid: pid_t? = nil, finishHold: Bool = false) {
        queue.async {
            guard pid == nil || state.session.pid == pid else { return }
            if finishHold, let id = state.hold?.id { state.endHold(id); return }
            state.clear()
        }
    }

    static func trigger(expectedPID: pid_t? = nil) {
        guard let pid = frontPID(), pid > 0, expectedPID == nil || pid == expectedPID, pid != getpid() else { return }
        let deadline = DispatchTime.now() + .milliseconds(650)
        queue.async {
            state.tap(pid: pid) { DispatchTime.now() < deadline && frontPID() == pid }
        }
    }
}
