import AppKit
import Carbon.HIToolbox

/// 全局快捷键：在别的软件里按也能把 Flipic 叫到前面或收起来。
/// 用 Carbon 的 RegisterEventHotKey，不需要辅助功能权限，沙盒里也能用
enum HotKey {
    private static var ref: EventHotKeyRef?
    private static var handlerInstalled = false
    static var onPress: (() -> Void)?
    private static var suspensionCount = 0
    private(set) static var generation: UInt32 = 0
    private static var desired: KeyCombo?
    static let registrationChanged = Notification.Name("epicz.hotKeyRegistrationChanged")
    private(set) static var registrationFailed = false {
        didSet {
            if oldValue != registrationFailed { NotificationCenter.default.post(name: registrationChanged, object: nil) }
        }
    }
    #if DEBUG
    static var simulateRegistration: ((KeyCombo) -> Bool)?
    private static var simulated = false
    #endif

    final class Suspension {
        fileprivate init() {
            suspensionCount += 1
            if suspensionCount == 1 { update() }
        }
        deinit {
            suspensionCount -= 1
            if suspensionCount == 0 { registerDesired() }
        }
    }

    static func suspend() -> Suspension { Suspension() }

    /// 按设置里的组合重新注册；没设就注销
    static func update() {
        desired = Shortcuts.combo(for: .toggleApp)
        registerDesired()
    }

    private static func registerDesired() {
        generation &+= 1
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        #if DEBUG
        simulated = false
        #endif
        guard suspensionCount == 0 else { return }
        guard let combo = desired, combo.isMenuCombo else { registrationFailed = false; return }
        #if DEBUG
        if let simulateRegistration {
            simulated = simulateRegistration(combo)
            registrationFailed = !simulated
            return
        }
        #endif
        installHandler()
        guard handlerInstalled else { registrationFailed = true; return }
        let m = combo.modifiers
        var carbon: UInt32 = 0
        if m.contains(.command) { carbon |= UInt32(cmdKey) }
        if m.contains(.option) { carbon |= UInt32(optionKey) }
        if m.contains(.control) { carbon |= UInt32(controlKey) }
        if m.contains(.shift) { carbon |= UInt32(shiftKey) }
        let id = EventHotKeyID(signature: OSType(0x464C5043), id: generation)   // 'FLPC'
        let status = RegisterEventHotKey(UInt32(combo.keyCode), carbon, id, GetApplicationEventTarget(), 0, &ref)
        registrationFailed = status != noErr
        if status != noErr { NSLog("HotKey register failed %d", status) }
    }

    private static func installHandler() {
        guard !handlerInstalled else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == OSType(0x464C5043) else { return OSStatus(eventNotHandledErr) }
            HotKey.enqueue(id.id)
            return noErr
        }, 1, &spec, nil, nil)
        handlerInstalled = status == noErr
    }

    static func enqueue(_ id: UInt32) {
        DispatchQueue.main.async {
            guard generation == id, suspensionCount == 0, isRegistered else { return }
            onPress?()
        }
    }

    static var isRegistered: Bool {
        #if DEBUG
        if simulated { return true }
        #endif
        return ref != nil
    }
}
