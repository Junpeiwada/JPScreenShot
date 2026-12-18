import Carbon.HIToolbox

/// 他アプリのメニューを閉じずに撮影を開始する。アプリの存続中だけ登録する。
@MainActor
enum CaptureShortcut {
    private static var action: (() -> Void)?
    nonisolated private static let signature: OSType = 0x4A505353 // JPSS

    static func register(_ capture: @escaping () -> Void) -> Bool {
        guard action == nil else { return false }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        var handler: EventHandlerRef?
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, _ in
            var id = EventHotKeyID()
            let result = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == CaptureShortcut.signature, id.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated { CaptureShortcut.action?() }
            return noErr
        }, 1, &type, nil, &handler)
        guard status == noErr else { return false }
        var key: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(kVK_ANSI_2), UInt32(cmdKey | shiftKey),
                                  EventHotKeyID(signature: signature, id: 1),
                                  target, 0, &key) == noErr else {
            RemoveEventHandler(handler)
            return false
        }
        action = capture
        return true
    }
}
