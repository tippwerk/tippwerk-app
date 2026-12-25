import UIKit

/// Voice input in place of the keys: an animation that follows the voice, status, cancel (✕)
/// and done (✓).
final class VoicePanel: UIView {
    enum Status {
        case starting, recording, transcribing(loading: KeyboardDictation.ModelLoad?)
        case failed(String, KeyboardDictation.Recovery?)
    }

    var onCancel: (() -> Void)?
    var onDone: (() -> Void)?
    var onRetry: (() -> Void)?
    var onOpenApp: (() -> Void)?

    private let theme: Theme
    private let pill = UIView()
    private let wave = VoiceVisualizer()
    private let label = UILabel()
    private let cancel = UIButton(type: .custom)
    private let done = UIButton(type: .custom)
    /// Circular countdown ring around `done` showing automatic silence-stop progress (0…1).
    private let silenceRing = CAShapeLayer()
    private var started: Date?
    private var timer: Timer?
    private var status: Status = .starting

    init(theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        pill.backgroundColor = theme.label.withAlphaComponent(0.06)
        pill.layer.borderColor = theme.label.withAlphaComponent(0.08).cgColor
        pill.layer.borderWidth = 1
        pill.layer.cornerCurve = .continuous
        pill.clipsToBounds = true
        addSubview(pill)
        wave.ink = theme.label
        wave.palette = Dictation.palette
        pill.addSubview(wave)
        pill.isUserInteractionEnabled = false
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.textColor = theme.label
        label.textAlignment = .center
        label.numberOfLines = 2
        // The microphone-permission message opens the app.
        label.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(primaryTapped)))
        addSubview(label)
        for (b, symbol) in [(cancel, "xmark"), (done, "checkmark")] {
            b.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)), for: .normal)
            b.layer.cornerRadius = 28
            b.layer.cornerCurve = .continuous
            addSubview(b)
        }
        cancel.backgroundColor = theme.specialKey
        cancel.tintColor = theme.label
        cancel.accessibilityLabel = String(localized: "Cancel")
        done.backgroundColor = theme.accent
        done.tintColor = theme.onAccent
        done.accessibilityLabel = String(localized: "Done")
        silenceRing.fillColor = UIColor.clear.cgColor
        silenceRing.strokeColor = theme.accent.withAlphaComponent(0.85).cgColor
        silenceRing.lineWidth = 3.5
        silenceRing.lineCap = .round
        silenceRing.strokeStart = 0
        silenceRing.strokeEnd = 0
        silenceRing.isHidden = true
        layer.addSublayer(silenceRing)
        cancel.addAction(UIAction { [weak self] _ in
            Feedback.click()
            self?.onCancel?()
        }, for: .touchUpInside)
        done.addAction(UIAction { [weak self] _ in
            Feedback.click()
            self?.primaryTapped()
        }, for: .touchUpInside)
        for b in [cancel, done] {
            b.addAction(UIAction { _ in
                UIView.animate(withDuration: 0.1, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    b.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
                }
            }, for: .touchDown)
            b.addAction(UIAction { _ in
                UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.65, initialSpringVelocity: 0.4,
                               options: [.beginFromCurrentState, .allowUserInteraction]) {
                    b.transform = .identity
                }
            }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        }
    }

    /// ✓ stops recording; after a failure the same button retries or opens the app.
    @objc private func primaryTapped() {
        switch status {
        case .failed(_, .retry?): onRetry?()
        case .failed(_, .openApp?): onOpenApp?()
        case .failed: break
        default: onDone?()
        }
    }

    private func setDoneSymbol(_ name: String, label text: String) {
        done.setImage(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)), for: .normal)
        done.accessibilityLabel = text
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The animation stops while the panel is hidden.
    override var isHidden: Bool {
        didSet { wave.isRunning = !isHidden }
    }

    func show(_ s: Status) {
        status = s
        timer?.invalidate()
        timer = nil
        setSilenceProgress(0)
        done.isHidden = false
        done.isEnabled = true
        done.alpha = 1
        pill.alpha = 1
        label.isUserInteractionEnabled = false
        setDoneSymbol("checkmark", label: String(localized: "Done"))
        switch s {
        case .starting:
            started = nil
            wave.palette = Dictation.palette
            label.text = String(localized: "Starting voice input …")
            wave.mode = .idle
            done.isEnabled = false
            done.alpha = 0.4
        case .recording:
            if started == nil {
                started = Date()
                Feedback.voiceStart(playSound: Dictation.soundFeedback)
            }
            updateTime()
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateTime() }
            wave.mode = .listening
        case .transcribing(let load):
            started = nil
            switch load {
            case .firstTime:
                label.text = String(localized: "Preparing the speech model …\nThis takes a while only the first time.")
            case .cached:
                label.text = String(localized: "Transcribing …")
                // Usually a moment; say why if it takes longer.
                timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                    self?.label.text = String(localized: "Loading the speech model …")
                }
            case nil:
                label.text = String(localized: "Transcribing …")
            }
            wave.mode = .thinking
            done.isHidden = true
        case .failed(let message, let recovery):
            started = nil
            label.text = message
            wave.mode = .idle
            pill.alpha = 0.4
            switch recovery {
            case .retry?: setDoneSymbol("arrow.clockwise", label: String(localized: "Try again"))
            case .openApp?:
                setDoneSymbol("arrow.up.forward.app", label: String(localized: "Open Tippwerk"))
                label.isUserInteractionEnabled = true
            case nil: done.isHidden = true
            }
        }
        // VoiceOver: say the new state (not the running timer).
        if let text = label.text { UIAccessibility.post(notification: .announcement, argument: text) }
    }

    /// Loudness 0…1 of the latest audio.
    func setLevel(_ value: Float) {
        guard case .recording = status else { return }
        wave.setLevel(CGFloat(value))
    }

    /// Progress (0…1) of the automatic silence-stop countdown ring around ✓.
    func setSilenceProgress(_ progress: Float) {
        let clamped = CGFloat(min(max(progress, 0), 1))
        CATransaction.begin()
        CATransaction.setDisableActions(clamped == 0)
        CATransaction.setAnimationDuration(0.12)
        silenceRing.isHidden = clamped <= 0.001
        silenceRing.strokeEnd = clamped
        CATransaction.commit()
    }

    private func updateTime() {
        let s = Int(Date().timeIntervalSince(started ?? Date()))
        label.text = String(localized: "Listening …") + String(format: "  %d:%02d", s / 60, s % 60)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let midY = bounds.height * 0.36
        let size: CGFloat = 56, side: CGFloat = 24, gap: CGFloat = 14
        cancel.frame = CGRect(x: side, y: midY - size / 2, width: size, height: size)
        done.frame = CGRect(x: bounds.width - side - size, y: midY - size / 2, width: size, height: size)
        let ringRadius = size / 2 + 4.5
        let ringCenter = CGPoint(x: done.frame.midX, y: done.frame.midY)
        silenceRing.frame = bounds
        silenceRing.path = UIBezierPath(
            arcCenter: ringCenter,
            radius: ringRadius,
            startAngle: -.pi / 2,
            endAngle: 1.5 * .pi,
            clockwise: true
        ).cgPath
        let pillX = cancel.frame.maxX + gap
        let height: CGFloat = 52
        pill.frame = CGRect(x: pillX, y: midY - height / 2, width: done.frame.minX - gap - pillX, height: height)
        pill.layer.cornerRadius = height / 2
        wave.frame = pill.bounds
        label.frame = CGRect(x: 20, y: midY + 40, width: bounds.width - 40, height: 44)
    }
}
