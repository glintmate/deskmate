import AppKit
import Carbon.HIToolbox
import SoketCore

/// 基于 Carbon RegisterEventHotKey 的全局快捷键（不需要辅助功能权限）。
@MainActor
final class HotkeyManager {
    static let shared = HotkeyManager()
    nonisolated static let signature: OSType = 0x534B_5454 // 'SKTT'

    var onTrigger: ((HotkeyAction) -> Void)?

    private var refs: [HotkeyAction: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    /// 注册失败的动作 → OSStatus。
    private(set) var failures: [HotkeyAction: OSStatus] = [:]
    private(set) var isSuspended = false

    private init() {}

    private static func id(for action: HotkeyAction) -> UInt32 {
        UInt32(HotkeyAction.allCases.firstIndex(of: action)! + 1)
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), soketHotKeyHandler, 1, &spec, nil, &handlerRef)
        if status != noErr {
            NSLog("Soket: InstallEventHandler 失败 \(status)")
        }
    }

    fileprivate func handle(hotKeyID: UInt32) {
        guard !isSuspended,
              let action = HotkeyAction.allCases.first(where: { Self.id(for: $0) == hotKeyID }) else { return }
        onTrigger?(action)
    }

    /// 注册单个快捷键，返回 OSStatus（noErr 表示成功）。
    @discardableResult
    private func register(_ combo: HotkeyCombo, for action: HotkeyAction) -> OSStatus {
        installHandlerIfNeeded()
        unregister(action)
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.signature, id: Self.id(for: action))
        let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            refs[action] = ref
            failures[action] = nil
        } else {
            failures[action] = status
        }
        return status
    }

    private func unregister(_ action: HotkeyAction) {
        if let ref = refs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
    }

    /// 按给定配置重新注册全部快捷键，返回失败项。
    @discardableResult
    func registerAll(_ combos: [HotkeyAction: HotkeyCombo]) -> [HotkeyAction: OSStatus] {
        unregisterAll()
        failures = [:]
        isSuspended = false
        for action in HotkeyAction.allCases {
            guard let combo = combos[action] else { continue }
            register(combo, for: action)
        }
        return failures
    }

    func unregisterAll() {
        for action in Array(refs.keys) { unregister(action) }
    }

    /// 录制快捷键期间暂停，否则按下的组合会被全局快捷键截走。
    func suspend() {
        isSuspended = true
        unregisterAll()
    }

    static func describe(_ status: OSStatus) -> String {
        if status == OSStatus(eventHotKeyExistsErr) { return L("该快捷键已被其他应用或系统占用") }
        if status == OSStatus(eventHotKeyInvalidErr) { return L("无效的快捷键") }
        return L("注册失败（错误 %@）", "\(status)")
    }
}

private func soketHotKeyHandler(_ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hkID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hkID
    )
    guard status == noErr, hkID.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
    let id = hkID.id
    MainActor.assumeIsolated {
        HotkeyManager.shared.handle(hotKeyID: id)
    }
    return noErr
}
