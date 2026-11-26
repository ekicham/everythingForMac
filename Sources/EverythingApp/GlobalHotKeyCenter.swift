import AppKit
import Carbon
import EverythingCore

/// Registers a system-wide global hotkey via Carbon `RegisterEventHotKey`
/// (works natively on macOS without requiring Accessibility TCC permissions).
final class GlobalHotKeyCenter {
    static let shared = GlobalHotKeyCenter()

    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let signature: OSType = 0x45564D43 // 'EVMC'

    private init() {
        installHandlerIfNeeded()
    }

    deinit {
        unregister()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func apply(preset: GlobalHotkeyPreset) {
        unregister()
        guard preset != .disabled else { return }

        let keyCode: UInt32
        let modifiers: UInt32

        switch preset {
        case .optionSpace:
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(optionKey)
        case .controlOptionSpace:
            keyCode = UInt32(kVK_Space)
            modifiers = UInt32(controlKey | optionKey)
        case .cmdShiftE:
            keyCode = UInt32(kVK_ANSI_E)
            modifiers = UInt32(cmdKey | shiftKey)
        case .cmdShiftF:
            keyCode = UInt32(kVK_ANSI_F)
            modifiers = UInt32(cmdKey | shiftKey)
        case .disabled:
            return
        }

        let hotKeyID = EventHotKeyID(signature: signature, id: 1)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData = userData, let event = event else {
                return OSStatus(eventNotHandledErr)
            }
            let center = Unmanaged<GlobalHotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if err == noErr && hkID.signature == center.signature {
                DispatchQueue.main.async {
                    center.onTrigger?()
                }
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
    }
}
