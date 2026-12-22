import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusBarController: NSObject {
    private let preferences: AppPreferences
    private let store: MetricsStore
    private let settingsWindow: SettingsWindowController
    private var statusItems: [Metric: NSStatusItem] = [:]
    private var metricButtons: [Metric: NSStatusBarButton] = [:]
    private var panels: [Metric: NSPanel] = [:]
    private var hostingControllers: [Metric: NSHostingController<AnyView>] = [:]
    private var panelLayoutSignatures: [Metric: [Int]] = [:]
    private var observesSnapshots = false
    private var lastLabels: [Metric: String] = [:]
    private var saturationAlerts: [Metric: SaturationAlert] = [:]
    private var lastAlertSample: Date?
    private var blinkTimer: Timer?
    private var blinkIsRed = false
    private var lastRedState: [Metric: Bool] = [:]
    private var subscriptions = Set<AnyCancellable>()
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var pendingMenuBarClick: (metric: Metric, button: Int)?
    private var menuBarDismissal: DispatchWorkItem?
    private var lastStatusActionTime: TimeInterval = 0
    private var idleTrim: DispatchWorkItem?

    init(preferences: AppPreferences) {
        self.preferences = preferences
        self.store = MetricsStore(refreshInterval: preferences.refreshInterval)
        self.settingsWindow = SettingsWindowController(preferences: preferences)
        super.init()
        configureStatusItem()
        bindPreferences()
        applyMetricVisibility()
        installOutsideClickMonitors()
        scheduleLabelRefresh()
    }

    private func preparePanel(for metric: Metric) {
        idleTrim?.cancel()
        let content = AnyView(MetricPopover(
            metric: metric,
            store: store,
            openSettings: { [weak self] in self?.showSettings() }
        ))
        if let host = hostingControllers[metric] {
            host.rootView = content
            return
        }
            let hostingController = NSHostingController(rootView: AnyView(MetricPopover(
                metric: metric,
                store: store,
                openSettings: { [weak self] in self?.showSettings() }
            )))
            let panel = MetricPanel(
                contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.contentViewController = hostingController
            hostingController.view.wantsLayer = true
            hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
            hostingController.view.layer?.cornerRadius = 16
            hostingController.view.layer?.masksToBounds = true
            panel.isFloatingPanel = true
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .statusBar
            // Status item clicks do not always activate an accessory app; keep the
            // non-activating panel visible until the explicit outside-click monitor closes it.
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panels[metric] = panel
            hostingControllers[metric] = hostingController
    }

    private func dismissPanel(_ metric: Metric) {
        cancelMenuBarDismissal()
        panels[metric]?.orderOut(nil)
        // Release the hosting graph and glass backing after the event completes.
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panels[metric], !panel.isVisible else { return }
            self.hostingControllers[metric]?.rootView = AnyView(EmptyView())
            self.hostingControllers[metric]?.view.layoutSubtreeIfNeeded()
            self.panelLayoutSignatures.removeValue(forKey: metric)
            self.idleTrim?.cancel()
            let trim = DispatchWorkItem { [weak self] in
                guard let self, !self.panels.values.contains(where: \.isVisible) else { return }
                DispatchQueue.global(qos: .background).async {
                    // Return unused allocator pages after UI teardown, off the UI thread.
                    _ = malloc_zone_pressure_relief(nil, 0)
                }
            }
            self.idleTrim = trim
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: trim)
        }
    }

    private func bindPreferences() {
        preferences.$showsCPU.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.applyMetricVisibility() }.store(in: &subscriptions)
        preferences.$showsGPU.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.applyMetricVisibility() }.store(in: &subscriptions)
        preferences.$showsRAM.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.applyMetricVisibility() }.store(in: &subscriptions)
        preferences.$refreshInterval.dropFirst().sink { [weak self] interval in
            self?.store.setRefreshInterval(interval)
            self?.scheduleLabelRefresh(interval: interval)
        }.store(in: &subscriptions)
    }

    private func applyMetricVisibility() {
        for metric in Metric.allCases { statusItems[metric]?.isVisible = isMetricVisible(metric) }
        for metric in Metric.allCases {
            guard !isMetricVisible(metric), let panel = panels[metric], panel.isVisible else { continue }
            dismissPanel(metric)
            store.hide(metric)
            metricButtons[metric]?.state = .off
        }
        refreshLabels()
    }

    private func isMetricVisible(_ metric: Metric) -> Bool {
        switch metric {
        case .cpu: preferences.showsCPU
        case .gpu: preferences.showsGPU
        case .memory: preferences.showsRAM
        }
    }

    private func scheduleLabelRefresh(interval: TimeInterval? = nil) {
        guard !observesSnapshots else { return }
        observesSnapshots = true
        // The sampling timer is the sole clock. Deliver after its snapshot commit.
        store.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.refreshLabels()
        }.store(in: &subscriptions)
    }

    private func showSettings() {
        for (metric, panel) in panels where panel.isVisible {
            dismissPanel(metric)
            store.hide(metric)
            metricButtons[metric]?.state = .off
        }
        settingsWindow.show()
    }

    private func refreshLabels() {
        let snapshot = store.snapshot
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        if lastAlertSample != snapshot.updatedAt {
            lastAlertSample = snapshot.updatedAt
            let now = ProcessInfo.processInfo.systemUptime
            for metric in Metric.allCases {
                let value: Double? = metric == .cpu ? snapshot.cpuPercent : metric == .memory ? snapshot.memoryPercent : snapshot.gpuPercent
                saturationAlerts[metric, default: SaturationAlert()].sample(value, at: now, maximumGap: max(5, preferences.refreshInterval) * 2 + 1)
            }
        }
        let sampleIsFresh = Date().timeIntervalSince(snapshot.updatedAt) <= max(5, preferences.refreshInterval) * 2 + 1
        let needsBlink = sampleIsFresh && Metric.allCases.contains { isMetricVisible($0) && saturationAlerts[$0]?.isActive == true }
        if needsBlink && blinkTimer == nil {
            blinkIsRed = true
            blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.blinkIsRed.toggle()
                    self.refreshLabels()
                }
            }
            blinkTimer?.tolerance = 0.1
        } else if !needsBlink {
            blinkTimer?.invalidate()
            blinkTimer = nil
            blinkIsRed = false
        }
        let orderedMetrics: [Metric] = [.memory, .gpu, .cpu]
        for metric in orderedMetrics {
            let label = statusLabel(for: metric, snapshot: snapshot)
            let red = saturationAlerts[metric]?.isActive == true && blinkIsRed
            guard lastLabels[metric] != label || lastRedState[metric] != red else { continue }
            lastLabels[metric] = label
            lastRedState[metric] = red
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: red ? NSColor.systemRed : NSColor.black]
            let title = NSAttributedString(string: label, attributes: attributes)
            let size = title.size()
            let image = NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { rect in
                title.draw(at: NSPoint(x: rect.minX, y: rect.minY))
                return true
            }
            // AppKit applies the menu bar's appearance and dimming to template images.
            image.isTemplate = !red
            let expanded = label.contains("100%")
            let width = expanded ? image.size.width + 16 : 45
            if statusItems[metric]?.length != width { statusItems[metric]?.length = width }
            metricButtons[metric]?.image = image
            let accessibleValue = label.contains("–")
                ? "unavailable" : String(label.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            metricButtons[metric]?.setAccessibilityLabel("\(metric.rawValue) usage: \(accessibleValue)")
        }

        resizeVisiblePanels()
    }

    private func configureStatusItem() {
        // Each metric is an independent system status item, with its own native
        // button and highlight. Creating them consecutively keeps the initial
        // layout adjacent; macOS owns their subsequent positioning.
        for metric in [Metric.memory, .gpu, .cpu] {
            let item = NSStatusBar.system.statusItem(withLength: 45)
            item.autosaveName = "MacMetrics.\(metric.rawValue)"
            guard let button = item.button else { continue }
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.tag = Metric.allCases.firstIndex(of: metric) ?? 0
            button.focusRingType = .none
            button.imagePosition = .imageOnly
            button.setAccessibilityHelp("Click to view \(metric.rawValue) details.")
            statusItems[metric] = item
            metricButtons[metric] = button
        }
    }

    private func statusLabel(for metric: Metric, snapshot: MetricSnapshot) -> String {
        let prefix: String
        let value: Double?
        switch metric {
        case .cpu: prefix = "C"; value = snapshot.cpuPercent
        case .gpu: prefix = "G"; value = snapshot.gpuPercent
        case .memory: prefix = "R"; value = snapshot.memoryPercent
        }
        guard let value else { return "\(prefix)\u{2009}–%" }
        let digits = String(format: "%.0f", min(100, max(0, value)))
        return prefix + "\u{2009}" + digits + "%"
    }

    private func resizeVisiblePanels() {
        for (metric, panel) in panels where panel.isVisible {
            guard let button = metricButtons[metric],
                  let hostingController = hostingControllers[metric] else { continue }
            let signature = layoutSignature(for: metric)
            guard panelLayoutSignatures[metric] != signature else { continue }
            panelLayoutSignatures[metric] = signature
            hostingController.view.layoutSubtreeIfNeeded()
            let measured = hostingController.sizeThatFits(in: NSSize(width: 340, height: 900))
            let size = NSSize(width: 340, height: max(210, measured.height))
            guard abs(panel.frame.height - size.height) > 1 else { continue }
            panel.setContentSize(size)
            position(panel, below: button)
        }
    }

    private func layoutSignature(for metric: Metric) -> [Int] {
        metric == .cpu ? store.snapshot.cpuCoreGroups.map { $0.usage.count } : []
    }

    private func installOutsideClickMonitors() {
        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [mouseEvents, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53, let metric = self.store.activeMetric,
                      self.panels[metric]?.isKeyWindow == true else { return event }
                if !(self.store.searchQueries[metric] ?? "").isEmpty {
                    self.store.searchQueries[metric] = ""
                } else {
                    self.closePanel(metric)
                }
                return nil
            }

            if event.type == .rightMouseDown,
               let button = self.metricButtons.values.first(where: {
                   event.window != nil && event.window === $0.window
               }) {
                self.showStatusMenu(at: button)
                return nil
            }
            self.handleOutsideClick(event)
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handleOutsideClick(event)
            }
        }
    }

    private func showStatusMenu(at button: NSStatusBarButton) {
        let menu = NSMenu()
        let quit = NSMenuItem(title: "Quit Mac Metrics", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
    }

    private func handleOutsideClick(_ event: NSEvent) {
        if event.type == .leftMouseUp || event.type == .rightMouseUp {
            finishMenuBarClick(button: event.buttonNumber)
            return
        }

        cancelMenuBarDismissal()
        guard let metric = store.activeMetric, let panel = panels[metric] else { return }
        if let window = event.window,
           window === panel || metricButtons.values.contains(where: { $0.window === window }) { return }

        let point = screenLocation(of: event)
        guard !panel.frame.contains(point) else { return }
        if NSScreen.screens.contains(where: { screen in
            let frame = screen.frame
            let menuBarHeight = max(NSStatusBar.system.thickness, frame.maxY - screen.visibleFrame.maxY)
            return point.x >= frame.minX && point.x < frame.maxX &&
                point.y <= frame.maxY && point.y >= frame.maxY - menuBarHeight
        }) {
            // Control Center can deliver a global mouse event before it forwards
            // the status item's action. Let the button finish the same click first.
            guard event.timestamp > lastStatusActionTime else { return }
            pendingMenuBarClick = (metric, event.buttonNumber)
            return
        }

        closePanel(metric)
    }

    private func screenLocation(of event: NSEvent) -> NSPoint {
        if let location = event.cgEvent?.location, let primaryScreen = NSScreen.screens.first {
            return NSPoint(x: location.x, y: primaryScreen.frame.maxY - location.y)
        }
        return event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
    }

    private func finishMenuBarClick(button: Int) {
        guard let click = pendingMenuBarClick, click.button == button else { return }
        pendingMenuBarClick = nil
        let dismissal = DispatchWorkItem { [weak self] in
            guard let self, self.store.activeMetric == click.metric else { return }
            self.closePanel(click.metric)
        }
        menuBarDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: dismissal)
    }

    private func cancelMenuBarDismissal() {
        pendingMenuBarClick = nil
        menuBarDismissal?.cancel()
        menuBarDismissal = nil
    }

    private func closePanel(_ metric: Metric) {
        store.hide(metric)
        dismissPanel(metric)
        metricButtons[metric]?.state = .off
    }

    @objc private func togglePopover(_ sender: NSButton) {
        guard Metric.allCases.indices.contains(sender.tag) else { return }
        let metric = Metric.allCases[sender.tag]
        lastStatusActionTime = ProcessInfo.processInfo.systemUptime
        cancelMenuBarDismissal()
        if store.activeMetric == metric {
            closePanel(metric)
            return
        }
        preparePanel(for: metric)
        guard let panel = panels[metric], let hostingController = hostingControllers[metric] else { return }
        if let otherMetric = store.activeMetric { closePanel(otherMetric) }
        store.show(metric)
        sender.state = .on
        hostingController.view.layoutSubtreeIfNeeded()
        let size = hostingController.sizeThatFits(in: NSSize(width: 340, height: 900))
        let height = max(210, size.height)
        panel.setContentSize(NSSize(width: 340, height: height))
        panelLayoutSignatures[metric] = layoutSignature(for: metric)
        position(panel, below: sender)
        panel.makeKeyAndOrderFront(nil)
        // Finish layout with the actual window geometry before its first display.
        hostingController.view.needsLayout = true
        hostingController.view.layoutSubtreeIfNeeded()
    }

    private func position(_ panel: NSPanel, below button: NSView) {
        guard let window = button.window else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let x = min(max(anchor.midX - panel.frame.width / 2, screen.minX + 8), screen.maxX - panel.frame.width - 8)
        let y = max(anchor.minY - panel.frame.height - 4, screen.minY + 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class MetricPanel: NSPanel {
    // Borderless panels cannot receive keyboard focus unless explicitly allowed.
    override var canBecomeKey: Bool { true }
}
