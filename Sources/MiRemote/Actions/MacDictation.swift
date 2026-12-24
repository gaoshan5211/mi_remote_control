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

        func clear() {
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
            queue.asyncAfter(deadline: .now() + .milliseconds(130)) { [self] in
                guard token == generation, let pid = session.pid else { return }
                let action = session.update(front: frontPID(), listening: SystemSpeechInput.running(),
                                            at: DispatchTime.now().uptimeNanoseconds, tap: false)
                if action == .finish { finish(pid: pid, valid: { frontPID() == pid }) }
                if token == generation && session.pid != nil { monitor(token) }
                else if token == generation { clear() }
            }
        }

        func finish(pid: pid_t, valid: () -> Bool) {
            guard valid(), validTarget(pid) else { clear(); return }
            if let item = command(pid: pid, valid: valid), stopItem(item) {
                guard valid(), frontPID() == pid else { clear(); return }
                AXUIElementSetMessagingTimeout(item, 0.45)
                _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
                log("已调用停止听写菜单")
                return
            }
            // 听写由系统输入法消费。postToPid 会越过它并把 Esc 交给 Claude。
            // 复核本次会话、前台窗口与活跃输入，最后一刻才在系统层按下。
            guard let (down, up) = ActionRunner().makeKeyStroke(key: "escape", mods: []),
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

    static func reset(pid: pid_t? = nil) {
        queue.async {
            if pid == nil || state.session.pid == pid { state.clear() }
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
