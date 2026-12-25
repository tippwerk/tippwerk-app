import AudioToolbox
import UIKit

/// Key sound and haptics for every tap in the keyboard (keys, suggestions, emoji, panels), so
/// all of them feel the same and follow the same settings.
enum Feedback {
    enum Sound { case key, delete, modifier }

    /// "Key sound" setting.
    static var soundEnabled = true
    /// "Haptics" setting; only works with Full Access.
    static var hapticsEnabled = false
    static var hapticIntensity: CGFloat = 0.6
    /// System sounds (delete, modifiers) need Full Access; without it every key uses the input click.
    static var hasFullAccess = false
    private static let generator = UIImpactFeedbackGenerator(style: .light)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    private static var lastSelectionHaptic: TimeInterval = 0

    /// Sound plus haptic for a tap. Letters use the input click (the system "Keyboard clicks"
    /// setting applies on top of ours); delete and modifiers use the system keyboard's own sounds.
    static func click(_ sound: Sound = .key) {
        if soundEnabled {
            switch sound {
            case .key: UIDevice.current.playInputClick()
            case .delete: hasFullAccess ? AudioServicesPlaySystemSound(1155) : UIDevice.current.playInputClick()
            case .modifier: hasFullAccess ? AudioServicesPlaySystemSound(1156) : UIDevice.current.playInputClick()
            }
        }
        haptic()
    }

    /// Haptic only (popups opening, delete-swipe steps); nil intensity: the setting's.
    static func haptic(intensity: CGFloat? = nil) {
        guard hapticsEnabled else { return }
        generator.impactOccurred(intensity: intensity ?? hapticIntensity)
        // Keeps the Taptic Engine ready for the next tap (the first one otherwise lags).
        generator.prepare()
    }

    /// Crisp, ultra-light Taptic tick for trackpad cursor steps (rate-limited so fast glides feel silky).
    static func cursorTick(minInterval: TimeInterval = 0.045) {
        guard hapticsEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSelectionHaptic >= minInterval else { return }
        lastSelectionHaptic = now
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    /// Distinct success haptic (e.g. after blocking a word).
    static func success() {
        guard hapticsEnabled else { return }
        notificationGenerator.notificationOccurred(.success)
    }

    /// Tactile (and optional subtle sound) feedback when voice input starts or finishes recording.
    static func voiceStart(playSound: Bool) {
        if playSound && soundEnabled && hasFullAccess {
            AudioServicesPlaySystemSound(1113)
        }
        haptic(intensity: 0.55)
    }

    static func voiceStop(playSound: Bool) {
        if playSound && soundEnabled && hasFullAccess {
            AudioServicesPlaySystemSound(1114)
        }
        haptic(intensity: 0.45)
    }

    /// Call on touch-down of anything that gives feedback later (on lift or after a hold).
    static func prepare() {
        if hapticsEnabled {
            generator.prepare()
            selectionGenerator.prepare()
            notificationGenerator.prepare()
        }
    }
}
