import Carbon
import CoreGraphics
import Foundation

enum InputTriggerKey: String, CaseIterable, Identifiable {
    case option
    case command
    case control
    case shift
    case function

    var id: String { rawValue }

    var title: String {
        switch self {
        case .option: "Option (⌥)"
        case .command: "Command (⌘)"
        case .control: "Control (⌃)"
        case .shift: "Shift (⇧)"
        case .function: "Fn / Globe"
        }
    }

    var keyCodes: Set<Int64> {
        switch self {
        case .option: [0x3A, 0x3D]
        case .command: [0x37, 0x36]
        case .control: [0x3B, 0x3E]
        case .shift: [0x38, 0x3C]
        case .function: [0x3F]
        }
    }

    var primaryKeyCode: CGKeyCode {
        CGKeyCode(keyCodes.min() ?? 0x3A)
    }

    var flag: CGEventFlags {
        switch self {
        case .option: .maskAlternate
        case .command: .maskCommand
        case .control: .maskControl
        case .shift: .maskShift
        case .function: .maskSecondaryFn
        }
    }
}

enum Key {
    /// Lets the event tap distinguish vRemoter-generated events from physical
    /// keyboards, Bluetooth buttons, and external remappers.
    static let syntheticMarker: Int64 = 0x4D_49_52_42 // "MIRB"

    /// Interval between the two edges of a synthesized tap.
    private static let tapInterval: TimeInterval = 0.06
    /// How long the tap waits for its own event tap to report both edges.
    private static let tapVerificationDelay: TimeInterval = 0.14

    /// Whether an event tap is currently able to observe our synthetic events.
    /// Set by `X6SearchSuppressor`; when false, verification and repair are
    /// skipped because "not observed" carries no information.
    static var syntheticObservationAvailable = false

    private static let observationLock = NSLock()
    private static var observedDownEdges = 0
    private static var observedUpEdges = 0

    /// Called by the event tap for every synthetic edge it actually receives.
    static func noteSyntheticEdge(isDown: Bool) {
        observationLock.lock()
        if isDown {
            observedDownEdges += 1
        } else {
            observedUpEdges += 1
        }
        observationLock.unlock()
    }

    private static func observedEdges() -> (down: Int, up: Int) {
        observationLock.lock()
        defer { observationLock.unlock() }
        return (observedDownEdges, observedUpEdges)
    }

    static func triggerDown(_ trigger: InputTriggerKey = AppStorage.inputTriggerKey) {
        post(trigger: trigger, keyDown: true)
    }

    static func triggerUp(_ trigger: InputTriggerKey = AppStorage.inputTriggerKey) {
        post(trigger: trigger, keyDown: false)
    }

    /// A deliberate short modifier click for Doubao's toggle mode.
    ///
    /// The pair is verified through vRemoter's own event tap. macOS can drop
    /// one edge of an injected modifier pair (secure input, an input method's
    /// own tap ahead of ours, or a redundant flagsChanged edge). An input
    /// method that toggles on the release edge then sees an orphan UP and ends
    /// up in the opposite state, which is what made voice input fail
    /// intermittently. When an edge is missing, the missing part is re-posted
    /// once so the input method still receives one complete click.
    static func triggerTap(
        _ trigger: InputTriggerKey = AppStorage.inputTriggerKey,
        completion: (() -> Void)? = nil
    ) {
        let before = observedEdges()
        post(trigger: trigger, keyDown: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + tapInterval) {
            post(trigger: trigger, keyDown: false)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + tapVerificationDelay
            ) {
                verifyAndRepair(trigger: trigger, before: before)
                completion?()
            }
        }
    }

    private static func verifyAndRepair(
        trigger: InputTriggerKey,
        before: (down: Int, up: Int)
    ) {
        guard syntheticObservationAvailable else { return }
        let now = observedEdges()
        let downSeen = now.down > before.down
        let upSeen = now.up > before.up
        guard !(downSeen && upSeen) else {
            print("[KEY] tap verified down=1 up=1")
            return
        }

        if !downSeen && upSeen {
            // The input method already saw an orphan release and toggled on it.
            // A complete click restores the intended state.
            print("[KEY] tap incomplete down=0 up=1 → repair full pair")
            post(trigger: trigger, keyDown: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + tapInterval) {
                post(trigger: trigger, keyDown: false)
            }
        } else if downSeen {
            print("[KEY] tap incomplete down=1 up=0 → repair release")
            post(trigger: trigger, keyDown: false)
        } else {
            print("[KEY] tap not observed down=0 up=0 → repair full pair")
            post(trigger: trigger, keyDown: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + tapInterval) {
                post(trigger: trigger, keyDown: false)
            }
        }
    }

    private static func post(trigger: InputTriggerKey, keyDown: Bool) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: trigger.primaryKeyCode,
            keyDown: keyDown
        ) else { return }
        // Keep every other modifier the user is physically holding. Clearing
        // the whole flag word on release used to desynchronize the system
        // modifier state whenever another modifier was down.
        var flags = CGEventSource.flagsState(.hidSystemState)
        if keyDown {
            flags.insert(trigger.flag)
        } else {
            flags.remove(trigger.flag)
        }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        event.post(tap: .cghidEventTap)
        if keyDown, IsSecureEventInputEnabled() {
            print("[KEY] ⚠️ 安全输入已启用，注入的修饰键可能被系统丢弃")
        }
        print(
            "[KEY] synthetic \(trigger.title) " +
            (keyDown ? "DOWN" : "UP") +
            " flags=0x\(String(flags.rawValue, radix: 16))"
        )
    }
}
