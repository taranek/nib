import Carbon.HIToolbox
import Cocoa

/// A system-wide hotkey (Carbon `RegisterEventHotKey`) that fires even when our
/// accessory app isn't frontmost. The callback is delivered on the main thread.
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private let action: () -> Void
    /// Every hotkey's handler sees every hotkey's events: the id tells them apart.
    private let id: UInt32
    private static var nextID: UInt32 = 1

    /// `keyCode` is a `kVK_*` virtual key; `modifiers` is a Carbon mask
    /// (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`). Returns nil if the
    /// combo couldn't be registered (e.g. already taken by another app).
    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        id = Self.nextID
        Self.nextID += 1

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: OSType(kEventHotKeyPressed))
        // No captures → converts to a C function pointer; context comes via userData.
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            var pressed = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr,
                  pressed.id == hotKey.id else { return OSStatus(eventNotHandledErr) }
            hotKey.action()
            return noErr
        }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec,
                                  selfPtr, &eventHandler) == noErr else { return nil }

        let keyID = EventHotKeyID(signature: OSType(0x4C_4F_43_4B), id: id)  // 'LOCK'
        guard RegisterEventHotKey(keyCode, modifiers, keyID, GetApplicationEventTarget(),
                                  0, &hotKeyRef) == noErr else { return nil }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}

/// Fires when ⌘ alone is tapped twice in quick succession. It only listens, so
/// ⌘ keeps working everywhere. Any key or click between the taps cancels it:
/// ⌘C ⌘C and ⌘Tab ⌘Tab are not double taps.
final class CommandDoubleTap {
    private var monitor: Any?
    private var taps = CommandTaps()

    init(action: @escaping () -> Void) {
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            // System-wide counts: they include keys the system swallows (⌘Tab).
            let kinds: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
            let input = kinds.reduce(UInt32(0)) {
                $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1)
            }
            let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if self?.taps.changed(command: held == .command, none: held.isEmpty,
                                  at: event.timestamp, input: input) == true { action() }
        }
    }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

/// The timing rules of a double tap, apart from where the events come from.
struct CommandTaps {
    private var downAt: TimeInterval?
    private var firstTapEnded: TimeInterval?
    private var inputBefore: UInt32 = 0

    /// Modifier keys changed. True when this ends the second of two quick taps.
    mutating func changed(command: Bool, none: Bool, at now: TimeInterval, input: UInt32) -> Bool {
        if command, downAt == nil {
            if let end = firstTapEnded, now - end < 0.3, input == inputBefore {
                downAt = now
            } else {
                self = CommandTaps(downAt: now, firstTapEnded: nil, inputBefore: input)
            }
            return false
        }
        guard none, let down = downAt, now - down < 0.25, input == inputBefore else {
            self = CommandTaps()   // held too long, another key, or another modifier
            return false
        }
        if firstTapEnded != nil { self = CommandTaps(); return true }
        downAt = nil
        firstTapEnded = now
        return false
    }

    init() {}
    private init(downAt: TimeInterval?, firstTapEnded: TimeInterval?, inputBefore: UInt32) {
        (self.downAt, self.firstTapEnded, self.inputBefore) = (downAt, firstTapEnded, inputBefore)
    }
}
