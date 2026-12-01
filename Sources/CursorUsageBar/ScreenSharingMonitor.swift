import Darwin
import Foundation

/// Resolves CoreGraphics' `CGSIsScreenWatcherPresent` dynamically so the app fails open
/// (stays visible) if Apple ever removes or renames the symbol.
private enum CoreGraphicsScreenWatcher {
    private typealias Fn = @convention(c) () -> Bool

    private static let symbol: Fn? = {
        let path = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        guard let handle = dlopen(path, RTLD_LAZY),
              let sym = dlsym(handle, "CGSIsScreenWatcherPresent")
        else { return nil }
        return unsafeBitCast(sym, to: Fn.self)
    }()

    static func isPresent() -> Bool {
        symbol?() ?? false
    }
}

/// Polls whether the screen is currently being shared or captured.
/// Only runs its timer while enabled.
@MainActor
final class ScreenSharingMonitor {
    typealias Probe = () -> Bool

    private(set) var isScreenSharing = false
    var onChange: ((Bool) -> Void)?

    private let probe: Probe
    private let pollInterval: TimeInterval
    private var timer: Timer?
    private var isEnabled = false

    init(pollInterval: TimeInterval = 1.0, probe: @escaping Probe = ScreenSharingMonitor.defaultProbe) {
        self.pollInterval = pollInterval
        self.probe = probe
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            start()
        } else {
            stop()
            updateState(false)
        }
    }

    func pollNow() {
        guard isEnabled else { return }
        updateState(probe())
    }

    private func start() {
        pollNow()
        guard timer == nil else { return }
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollNow() }
        }
        t.tolerance = pollInterval * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func updateState(_ newValue: Bool) {
        guard newValue != isScreenSharing else { return }
        isScreenSharing = newValue
        onChange?(newValue)
    }

    deinit {
        timer?.invalidate()
    }

    nonisolated static func defaultProbe() -> Bool {
        CoreGraphicsScreenWatcher.isPresent()
    }
}
