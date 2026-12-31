import ScrcpyCore
import UIKit

/// The full-screen stream with its floating controls.
final class StreamViewController: UIViewController {
    private let controller: StreamController
    private let video = StreamView()
    private let keyboard = KeyboardView()
    private let handle = UIButton(type: .system)
    private let bar = UIStackView()
    private let more = UIButton(type: .system)
    private let meterLabel = UILabel()
    private let panel = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let statusLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    private var link: CADisplayLink?
    private var lastMeterTime: CFTimeInterval = 0
    private var videoSize = VideoSize(width: 0, height: 0)
    private var targetScreenOff = false
    private var lastPing: Double?
    private var paused = false

    private let presenter: PicturePresenter

    private static let smoothKey = "smoothMotion"
    private static let meterKey = "showMeter"

    init(controller: StreamController) {
        self.controller = controller
        UserDefaults.standard.register(defaults: [Self.smoothKey: true])
        presenter = PicturePresenter(
            layer: video.videoLayer, meter: controller.meter, smooth: UserDefaults.standard.bool(forKey: Self.smoothKey)
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Screen behaviour

    override var prefersStatusBarHidden: Bool { true }
    // The first swipe from an edge belongs to the game, not to iOS.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if videoSize.width == 0 { return .allButUpsideDown }
        return videoSize.width > videoSize.height ? .landscape : .portrait
    }

    private func followVideoOrientation() {
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(
                .iOS(interfaceOrientations: supportedInterfaceOrientations)
            )
        } else {
            let landscape = videoSize.width > videoSize.height
            let current = view.window?.windowScene?.interfaceOrientation
            if current?.isLandscape != landscape {
                let wanted: UIInterfaceOrientation = landscape ? .landscapeRight : .portrait
                UIDevice.current.setValue(wanted.rawValue, forKey: "orientation")
            }
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    // MARK: Life

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        buildViews()

        video.tracker = TouchTracker { [weak self] in self?.controller.send($0) }
        keyboard.onText = { [weak self] text in
            if text == "\n" {
                self?.controller.send(ControlMessages.press(.enter))
            } else {
                self?.controller.type(text)
            }
        }
        keyboard.onDelete = { [weak self] in self?.controller.send(ControlMessages.press(.delete)) }

        controller.onStatus = { [weak self] in self?.showStatus($0) }
        controller.onVideoSize = { [weak self] in self?.setVideoSize($0) }
        controller.onClipboard = { UIPasteboard.general.string = $0 }
        controller.onFrame = { [presenter] in presenter.receive($0) }

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        center.addObserver(
            self, selector: #selector(enterForeground), name: UIApplication.willEnterForegroundNotification, object: nil
        )
        controller.start()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        guard link == nil else { return }
        let link = CADisplayLink(target: FrameTarget(self), selector: #selector(FrameTarget.tick))
        let fps = Float(UIScreen.main.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        link?.invalidate()
        link = nil
    }

    // iOS freezes the app in the background, which would leave the other phone
    // streaming to nobody.
    @objc private func enterBackground() {
        if case .failed = controller.status { return }
        paused = true
        video.releaseFingers()
        controller.stop()
    }

    @objc private func enterForeground() {
        guard paused else { return }
        paused = false
        targetScreenOff = false
        controller.start()
    }

    @objc private func disconnect() {
        video.releaseFingers()
        controller.stop()
        dismiss(animated: true)
    }

    // MARK: Picture

    fileprivate func refresh(_ link: CADisplayLink) {
        presenter.refresh(period: link.targetTimestamp - link.timestamp)
        if link.timestamp - lastMeterTime >= 1 {
            lastMeterTime = link.timestamp
            updateMeter()
        }
    }

    private func setVideoSize(_ size: VideoSize) {
        videoSize = size
        video.setVideoSize(size)
        followVideoOrientation()
    }

    private func updateMeter() {
        let reading = controller.meter.take()
        guard UserDefaults.standard.bool(forKey: Self.meterKey), controller.status == .streaming else {
            meterLabel.isHidden = true
            return
        }
        meterLabel.isHidden = false
        meterLabel.text = String(
            format: " %.0f shown / %.0f received FPS   delay %.0f ms   %.1f / %d Mbps   ping %@ ",
            reading.shownFps, reading.receivedFps, reading.delayMs, reading.mbps,
            controller.device.settings.bitrateMbps, lastPing.map { String(format: "%.0f ms", $0) } ?? "-"
        )
        controller.ping { [weak self] in self?.lastPing = $0 }
    }

    // MARK: Status

    private func showStatus(_ status: StreamController.Status) {
        var retry: String?
        switch status {
        case .connecting:
            statusLabel.text = "Connecting to \(controller.device.title)"
        case .waitingForApproval:
            statusLabel.text = "On the other phone, tick \"Always allow\" and tap Allow.\n\n"
                + "If nothing happens after that, tap Connect again."
            retry = "Connect again"
        case .starting:
            statusLabel.text = "Starting the stream"
        case .reconnecting:
            statusLabel.text = "Connection lost. Reconnecting"
        case let .failed(message):
            statusLabel.text = message
            retry = "Try again"
        case .streaming:
            break
        }
        if status != .streaming { video.releaseFingers() }
        panel.isHidden = status == .streaming
        retryButton.isHidden = retry == nil
        retryButton.setTitle(retry, for: .normal)
        if case .failed = status { spinner.stopAnimating() } else { spinner.startAnimating() }
    }

    @objc private func retry() { controller.start() }

    // MARK: Controls

    private func buildViews() {
        for item in [video, keyboard, meterLabel, bar, handle, panel] as [UIView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        keyboard.isUserInteractionEnabled = false

        meterLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        meterLabel.textColor = .systemYellow
        meterLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        meterLabel.adjustsFontSizeToFitWidth = true
        meterLabel.minimumScaleFactor = 0.6
        meterLabel.isHidden = true

        let press: (AndroidKey) -> () -> Void = { key in
            { [weak self] in self?.controller.send(ControlMessages.press(key)) }
        }
        addToBar("chevron.backward", "Back", press(.back))
        addToBar("circle", "Home", press(.home))
        addToBar("square.on.square", "Recent apps", press(.appSwitch))
        addToBar("keyboard", "Keyboard") { [weak self] in self?.toggleKeyboard() }
        style(more, "ellipsis", "More")
        more.showsMenuAsPrimaryAction = true
        bar.addArrangedSubview(more)
        addToBar("xmark", "Disconnect") { [weak self] in self?.disconnect() }
        bar.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        bar.layer.cornerRadius = 22
        bar.isHidden = true
        rebuildMenu()

        style(handle, "slider.horizontal.3", "Controls")
        handle.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        handle.layer.cornerRadius = 22
        handle.alpha = 0.6
        handle.addAction(UIAction { [weak self] _ in self?.bar.isHidden.toggle() }, for: .touchUpInside)
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragHandle)))

        statusLabel.textColor = .white
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        spinner.color = .white
        retryButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        retryButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
        let close = UIButton(type: .system)
        close.setTitle("Close", for: .normal)
        close.addTarget(self, action: #selector(disconnect), for: .touchUpInside)
        panel.axis = .vertical
        panel.spacing = 18
        panel.alignment = .center
        panel.isLayoutMarginsRelativeArrangement = true
        panel.layoutMargins = UIEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        panel.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        panel.layer.cornerRadius = 16
        [spinner, statusLabel, retryButton, close].forEach(panel.addArrangedSubview)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            video.topAnchor.constraint(equalTo: view.topAnchor),
            video.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            video.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            video.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboard.topAnchor.constraint(equalTo: view.topAnchor),
            keyboard.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboard.widthAnchor.constraint(equalToConstant: 1),
            keyboard.heightAnchor.constraint(equalToConstant: 1),
            meterLabel.topAnchor.constraint(equalTo: safe.topAnchor),
            meterLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            meterLabel.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -8),
            bar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 20),
            bar.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            handle.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            handle.topAnchor.constraint(equalTo: safe.topAnchor, constant: 80),
            panel.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            panel.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            panel.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            panel.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -24),
        ])
        // As wide as those limits allow, however short the text is.
        let wide = panel.widthAnchor.constraint(equalToConstant: 480)
        wide.priority = .defaultHigh
        wide.isActive = true
        showStatus(controller.status)
    }

    private func style(_ button: UIButton, _ symbol: String, _ name: String) {
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.tintColor = .white
        button.accessibilityLabel = name
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 48).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
    }

    private func addToBar(_ symbol: String, _ name: String, _ action: @escaping () -> Void) {
        let button = UIButton(type: .system)
        style(button, symbol, name)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        bar.addArrangedSubview(button)
    }

    private func toggleKeyboard() {
        _ = keyboard.isFirstResponder ? keyboard.resignFirstResponder() : keyboard.becomeFirstResponder()
    }

    private func rebuildMenu() {
        let defaults = UserDefaults.standard
        func item(_ title: String, _ symbol: String, on: Bool = false, _ action: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), state: on ? .on : .off) { [weak self] _ in
                action()
                self?.rebuildMenu()
            }
        }
        more.menu = UIMenu(children: [
            item("Paste to the phone", "doc.on.clipboard") { [weak self] in
                if let text = UIPasteboard.general.string { self?.controller.type(text) }
            },
            item("Notifications", "bell") { [weak self] in self?.controller.send(ControlMessages.notifications) },
            item("Rotate", "rotate.right") { [weak self] in self?.controller.send(ControlMessages.rotate) },
            item("Phone's volume up", "speaker.plus") { [weak self] in
                self?.controller.send(ControlMessages.press(.volumeUp))
            },
            item("Phone's volume down", "speaker.minus") { [weak self] in
                self?.controller.send(ControlMessages.press(.volumeDown))
            },
            item(targetScreenOff ? "Turn phone's screen on" : "Turn phone's screen off", "moon") { [weak self] in
                guard let self = self else { return }
                self.targetScreenOff.toggle()
                self.controller.send(ControlMessages.displayPower(on: !self.targetScreenOff))
            },
            item("Smooth motion", "waveform.path", on: presenter.smooth) { [weak self] in self?.toggleSmooth() },
            item("FPS and ping", "speedometer", on: defaults.bool(forKey: Self.meterKey)) {
                defaults.set(!defaults.bool(forKey: Self.meterKey), forKey: Self.meterKey)
            },
        ])
    }

    private func toggleSmooth() {
        presenter.smooth.toggle()
        UserDefaults.standard.set(presenter.smooth, forKey: Self.smoothKey)
    }

    @objc private func dragHandle(_ pan: UIPanGestureRecognizer) {
        let move = pan.translation(in: view)
        pan.setTranslation(.zero, in: view)
        // A transform keeps the button in place when the layout runs again.
        var shift = handle.transform.translatedBy(x: move.x, y: move.y)
        let base = CGPoint(x: handle.center.x, y: handle.center.y)
        let area = view.bounds.insetBy(dx: 30, dy: 30)
        shift.tx = min(max(base.x + shift.tx, area.minX), area.maxX) - base.x
        shift.ty = min(max(base.y + shift.ty, area.minY), area.maxY) - base.y
        handle.transform = shift
    }

    override func viewWillTransition(
        to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        handle.transform = .identity
    }
}

/// CADisplayLink keeps its target alive, so it must not hold the screen itself.
@MainActor
private final class FrameTarget: NSObject {
    private weak var owner: StreamViewController?
    init(_ owner: StreamViewController) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.refresh(link) }
}
