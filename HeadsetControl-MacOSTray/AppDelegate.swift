import Cocoa
import UserNotifications

@MainActor class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    // Sidetone level values from UserDefaults
    var sidetoneLevelsFromSettings: [(String, Int)] {
        let off = AppDefaults.validatedSidetone(AppDefaults.standard.object(forKey: "sidetoneOff"), fallback: AppDefaults.sidetoneValues[0])
        let low = AppDefaults.validatedSidetone(AppDefaults.standard.object(forKey: "sidetoneLow"), fallback: AppDefaults.sidetoneValues[1])
        let mid = AppDefaults.validatedSidetone(AppDefaults.standard.object(forKey: "sidetoneMid"), fallback: AppDefaults.sidetoneValues[2])
        let high = AppDefaults.validatedSidetone(AppDefaults.standard.object(forKey: "sidetoneHigh"), fallback: AppDefaults.sidetoneValues[3])
        let max = AppDefaults.validatedSidetone(AppDefaults.standard.object(forKey: "sidetoneMax"), fallback: AppDefaults.sidetoneValues[4])
        return [
            (NSLocalizedString("Off", comment: "Sidetone level Off"), off),
            (NSLocalizedString("Low", comment: "Sidetone level Low"), low),
            (NSLocalizedString("Medium", comment: "Sidetone level Medium"), mid),
            (NSLocalizedString("High", comment: "Sidetone level High"), high),
            (NSLocalizedString("Maximum", comment: "Sidetone level Maximum"), max)
        ]
    }
    var microphoneVolumeLevelsFromSettings: [(String, Int)] {
        configuredLevels(keys: AppDefaults.microphoneVolumeKeys, values: AppDefaults.microphoneVolumeValues,
                         range: AppDefaults.microphoneVolumePresetRange)
    }

    var headsetVolumeLevelsFromSettings: [(String, Int)] {
        configuredLevels(keys: AppDefaults.headsetVolumeKeys, values: AppDefaults.headsetVolumeValues,
                         range: AppDefaults.headsetVolumePresetRange)
    }

    var bluetoothCallVolumeLevelsFromSettings: [(String, Int)] {
        configuredLevels(keys: AppDefaults.bluetoothCallVolumeKeys, values: AppDefaults.bluetoothCallVolumeValues,
                         range: AppDefaults.bluetoothCallVolumePresetRange)
    }

    var lightColorsFromSettings: [HeadsetLightColor] {
        zip(AppDefaults.lightColorKeys, AppDefaults.lightColorValues).map { key, fallback in
            HeadsetLightColor(rgb: AppDefaults.validatedLightColor(AppDefaults.standard.object(forKey: key), fallback: fallback))
        }
    }

    private func configuredLevels(keys: [String], values: [Int], range: ClosedRange<Int>) -> [(String, Int)] {
        zip(keys, values).enumerated().map { index, entry in
            (NSLocalizedString(AppDefaults.levelPresetNames[index], comment: "Configured level preset"),
             AppDefaults.validatedLevelPreset(AppDefaults.standard.object(forKey: entry.0), range: range, fallback: entry.1))
        }.filter { $0.1 != -1 }
    }

    private let headsetController: HeadsetController
    let equalizerSettings: EqualizerSettingsModel
    let testMode = TestModeState()
    private let lifecycleObserver: HeadsetLifecycleObserving
    private weak var trackingMenu: NSMenu?
    private var notificationCenter: UNUserNotificationCenter?
    private var stopping = false
    private var lastRequestedProfile: Int?
    private var lastNotificationEnabled: Bool?
    private var lastNotificationThreshold: Int?
    private let lowBatteryNotifications: LowBatteryNotifications
    private var statusBatteryText: String?
    private var microphoneMuteStatuses: [Result<Bool, HeadsetFailure>?] = []
    private(set) var statusIcon: AppIconProvider.StatusIcon = .headset
    // Last title applied to AppKit, also observable in tests without a live status item.
    private(set) var statusTitle = ""
    // Acknowledgements belong to one attachment and never become telemetry.
    private var lastAppliedSidetone: [HeadsetTarget: (mode: HeadsetSidetoneMode, level: Int)] = [:]
    private var telemetryFailures: [HeadsetFailure] = []
    private(set) var refreshFailure: HeadsetFailure?
    private(set) var commandFailure: String?
    // A nil target represents the app-wide startup authorization request.
    private var notificationIssue: (target: HeadsetTarget?, failure: NotificationFailure)?
    var notificationFailure: NotificationFailure? { notificationIssue?.failure }

    override init() {
        _ = AppDefaults.standard
        lowBatteryNotifications = LowBatteryNotifications(delivery: SystemLowBatteryNotificationDelivery())
        headsetController = HeadsetController(provider: HeadsetControlService(), executor: HeadsetIOWorker.shared)
        equalizerSettings = EqualizerSettingsModel()
        lifecycleObserver = HeadsetLifecycleObserver()
        super.init()
        bindHeadsetController()
    }

    init(headsetController: HeadsetController, notificationDelivery: LowBatteryNotificationDelivering? = nil,
         lifecycleObserver: HeadsetLifecycleObserving? = nil, equalizerSettings: EqualizerSettingsModel? = nil) {
        _ = AppDefaults.standard
        lowBatteryNotifications = LowBatteryNotifications(delivery: notificationDelivery ?? SystemLowBatteryNotificationDelivery())
        self.headsetController = headsetController
        self.equalizerSettings = equalizerSettings ?? EqualizerSettingsModel()
        self.lifecycleObserver = lifecycleObserver ?? HeadsetLifecycleObserver()
        super.init()
        bindHeadsetController()
    }

    private func bindHeadsetController() {
        headsetController.updateRefreshInterval(updateInterval)
        headsetController.onRefresh = { [weak self] result in self?.applyRefresh(result) }
        headsetController.onSnapshotInvalidated = { [weak self] in
            guard let self, !self.stopping else { return }
            self.lowBatteryNotifications.suspend()
            self.equalizerSettings.invalidate()
            self.lastAppliedSidetone.removeAll()
            self.updateStatusPresentation()
        }
        equalizerSettings.onApply = { [weak self] curve, target, completion in
            guard let self, !self.stopping, self.headsetController.snapshotState == .fresh,
                  self.headsetController.snapshot.devices?.contains(where: {
                      $0.target == target && curve.isCompatible(with: $0)
                  }) == true else {
                completion(.failure(.init(operation: .equalizer, kind: .targetUnavailable)))
                return
            }
            let name = self.headsetController.snapshot.devices?.first(where: { $0.target == target })?.name ?? ""
            self.performControlCommand(.customEqualizer(curve), on: target, deviceName: name, completion: completion)
        }
        lowBatteryNotifications.isStillAllowed = { [weak self] notice in
            guard let self, !self.stopping else { return false }
            return self.headsetController.snapshotState == .fresh
                && AppDefaults.standard.bool(forKey: "notifyOnLowBattery") && notice.level <= self.lowBatteryThreshold
                && notice.target.accepts(testProfile: self.currentTestProfile)
        }
        lowBatteryNotifications.onFailure = { [weak self] target, error in
            self?.notificationIssue = (target, error)
            self?.updateStatusPresentation()
        }
        lowBatteryNotifications.onSuccess = { [weak self] target in
            guard let self, let issue = self.notificationIssue,
                  issue.target == nil || issue.target == target else { return }
            self.notificationIssue = nil
            self.updateStatusPresentation()
        }
    }

    private func runControlAction(_ sender: NSMenuItem, command: (Int) -> HeadsetCommand) {
        guard !stopping, let action = sender.representedObject as? HeadsetMenuAction,
              let target = action.target else { return }
        performControlCommand(command(action.value), on: target, deviceName: action.deviceName)
    }

    // Settings have no menu item target. Select one safely addressable supporting
    // device from a current observation; the service rechecks its attachment.
    func performANCSettingsCommand(_ command: HeadsetCommand) {
        guard !stopping else { return }
        let capability: HeadsetCapability
        switch command {
        case .ancStartupMode: capability = .ancStartupMode
        case .ancButtonModes: capability = .ancButtonModes
        default: return
        }
        guard headsetController.snapshotState == .fresh,
              let device = headsetController.snapshot.devices?.first(where: {
                  $0.capabilities.contains(capability.legacyCapabilityString)
                      && $0.target?.accepts(testProfile: currentTestProfile) == true
              }), let target = device.target else {
            commandFailure = HeadsetFailure(operation: .command, kind: .targetUnavailable).message
            updateStatusPresentation()
            return
        }
        performControlCommand(command, on: target, deviceName: device.name)
    }

    private func performControlCommand(_ command: HeadsetCommand, on target: HeadsetTarget, deviceName: String,
                                       completion: @escaping (Result<Void, HeadsetFailure>) -> Void = { _ in }) {
        let generation = equalizerSettings.generation
        headsetController.perform(command, on: target,
                                  testProfile: currentTestProfile) { [weak self] result in
            guard let self, !self.stopping else { return }
            switch result {
            case .success:
                self.commandFailure = nil
                if case .equalizerPreset(let index) = command {
                    self.equalizerSettings.record(.preset(index), on: target, generation: generation)
                }
            case .failure(let error):
                guard !error.isCancelled else { completion(result); return }
                self.commandFailure = deviceName.isEmpty ? error.message : "\(deviceName): \(error.message)"
            }
            completion(result)
            self.updateStatusPresentation()
        }
    }

    @objc func setANC(_ sender: NSMenuItem) {
        runControlAction(sender) { .anc($0) }
    }

    @objc func setEqualizerPreset(_ sender: NSMenuItem) {
        runControlAction(sender) { .equalizerPreset($0) }
    }

    @objc func applySavedEqualizer(_ sender: NSMenuItem) {
        guard !stopping, let action = sender.representedObject as? HeadsetEqualizerMenuAction else { return }
        equalizerSettings.apply(action.curve, to: action.target)
    }

    @objc func editEqualizer(_ sender: NSMenuItem) {
        guard !stopping, let usbID = sender.representedObject as? HeadsetUSBID else { return }
        equalizerSettings.select(usbID)
        openSettings()
    }

    @objc func setRotateToMute(_ sender: NSMenuItem) {
        runControlAction(sender) { .rotateToMute($0 != 0) }
    }

    @objc func setVoicePrompts(_ sender: NSMenuItem) {
        runControlAction(sender) { .voicePrompts($0 != 0) }
    }

    @objc func setInactiveTime(_ sender: NSMenuItem) {
        runControlAction(sender) { .inactiveTime($0) }
    }

    @objc func setLights(_ sender: NSMenuItem) {
        runControlAction(sender) { .lights($0 != 0) }
    }

    @objc func setLightColor(_ sender: NSMenuItem) {
        runControlAction(sender) { .lightColor(HeadsetLightColor(rgb: $0)) }
    }

    @objc func setSidetoneLevel(_ sender: NSMenuItem) {
        guard !stopping, let action = sender.representedObject as? HeadsetMenuAction,
              let target = action.target else { return }
        guard let device = currentSidetoneDevice(target, mode: action.sidetoneMode) else {
            commandFailure = HeadsetFailure(operation: .command, kind: .targetUnavailable).message
            updateStatusPresentation()
            return
        }
        performControlCommand(.sidetone(action.value), on: target, deviceName: device.name) { [weak self] result in
            guard let self, case .success = result,
                  let current = self.currentSidetoneDevice(target, mode: action.sidetoneMode),
                  current.sidetone == nil else { return }
            self.lastAppliedSidetone[target] = (action.sidetoneMode, action.value)
        }
    }

    private func currentSidetoneDevice(_ target: HeadsetTarget, mode: HeadsetSidetoneMode) -> HeadsetDevice? {
        guard headsetController.snapshotState == .fresh, target.accepts(testProfile: currentTestProfile) else { return nil }
        return headsetController.snapshot.devices?.first {
            $0.target == target && $0.sidetoneMode == mode && $0.capabilities.contains("CAP_SIDETONE")
        }
    }

    @objc func setHeadsetVolume(_ sender: NSMenuItem) {
        runControlAction(sender) { .headsetVolume($0) }
    }

    @objc func setMicrophoneVolume(_ sender: NSMenuItem) {
        runControlAction(sender) { .microphoneVolume($0) }
    }

    @objc func setNoiseFilter(_ sender: NSMenuItem) {
        runControlAction(sender) { .noiseFilter($0) }
    }

    @objc func setVolumeLimiter(_ sender: NSMenuItem) {
        runControlAction(sender) { .volumeLimiter($0 != 0) }
    }

    @objc func setMicrophoneMuteLedBrightness(_ sender: NSMenuItem) {
        runControlAction(sender) { .microphoneMuteLedBrightness($0) }
    }

    @objc func setBluetoothWhenPoweredOn(_ sender: NSMenuItem) {
        runControlAction(sender) { .bluetoothWhenPoweredOn($0 != 0) }
    }

    @objc func setBluetoothCallVolume(_ sender: NSMenuItem) {
        runControlAction(sender) { .bluetoothCallVolume($0) }
    }

    private var currentTestProfile: Int {
        testMode.profile
    }

    var updateInterval: Int {
        get { AppDefaults.validatedUpdateInterval(AppDefaults.standard.object(forKey: "updateInterval")) }
        set { AppDefaults.standard.set(AppDefaults.validatedUpdateInterval(newValue), forKey: "updateInterval") }
    }

    var lowBatteryThreshold: Int {
        get { AppDefaults.validatedLowBatteryThreshold(AppDefaults.standard.object(forKey: "lowBatteryThreshold")) }
        set { AppDefaults.standard.set(AppDefaults.validatedLowBatteryThreshold(newValue), forKey: "lowBatteryThreshold") }
    }

    var statusItem: NSStatusItem?
    var statusMenu: NSMenu?

    var statusUpdateTimer: Timer?
    var latestDevices: [[String: Any]]? = nil
    private var activeTimerInterval: Int?
    private var appearanceObservation: NSKeyValueObservation?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        observeApplicationAppearance()
        startLifecycleObservation()

        // Request notification authorization and set delegate
        SystemLowBatteryNotificationDelivery().authorize { [weak self] result in
            guard let self, !self.stopping else { return }
            if case .failure(let error) = result {
                self.notificationIssue = (nil, error)
                self.updateStatusPresentation()
            }
        }
        notificationCenter = UNUserNotificationCenter.current()
        notificationCenter?.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.image = AppIconProvider.image(for: statusIcon)

        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
        statusMenu = menu

        // Observe refresh notification
        NotificationCenter.default.addObserver(self, selector: #selector(handleRefreshNotification), name: .refreshHeadsetStatus, object: nil)

        // Start timer for periodic updates
        startStatusUpdateTimer()

        // Initial update
        updateStatusItem()

        // Observe defaults changes so updateInterval takes effect immediately
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleUserDefaultsChanged(_:)),
            name: UserDefaults.didChangeNotification,
            object: UserDefaults.standard
        )
    }

    func startLifecycleObservation() {
        guard !stopping else { return }
        lifecycleObserver.start { [weak self] event in
            guard let self, !self.stopping else { return }
            switch event {
            case .willSleep: self.headsetController.invalidateSnapshot()
            case .resume: self.headsetController.recover(testProfile: self.currentTestProfile)
            case .usbChanged:
                // Physical USB events must not create test-profile work.
                if self.currentTestProfile == 0 { self.headsetController.recover(testProfile: 0) }
            }
        }
    }

    private func observeApplicationAppearance() {
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.updateApplicationIcon()
            }
        }
    }

    private func updateApplicationIcon() {
        guard !stopping else { return }
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        if let icon = AppIconProvider.image(isDark: isDark) {
            NSApp.applicationIconImage = icon
        }
    }

    func startStatusUpdateTimer() {
        guard !stopping else { return }
        statusUpdateTimer?.invalidate()

        let interval = updateInterval
        activeTimerInterval = interval

        let timer = Timer(timeInterval: Double(interval), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        timer.tolerance = min(30, Double(interval) * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        statusUpdateTimer = timer
        headsetController.updateRefreshInterval(interval)
        if currentTestProfile == lastRequestedProfile, headsetController.snapshotState == .fresh {
            equalizerSettings.update(devices: headsetController.snapshot.devices ?? [], isFresh: true, testProfile: currentTestProfile)
        }
        updateStatusPresentation() // An increased interval may restore age-expired cached data.
    }

    // Notifications may be posted from any thread. Read defaults and touch
    // AppKit/coordinator state only after entering the main actor.
    @objc nonisolated func handleRefreshNotification() {
        HeadsetMainRunLoop.perform { [weak self] in self?.updateStatusItem() }
    }

    @objc nonisolated func handleUserDefaultsChanged(_ notification: Notification) {
        HeadsetMainRunLoop.perform { [weak self] in
            guard let self, !self.stopping else { return }
            AppDefaults.validate(in: AppDefaults.standard)
            if self.updateInterval != self.activeTimerInterval { self.startStatusUpdateTimer() }
            if self.currentTestProfile != self.lastRequestedProfile
                || AppDefaults.standard.bool(forKey: "notifyOnLowBattery") != self.lastNotificationEnabled
                || self.lowBatteryThreshold != self.lastNotificationThreshold {
                self.lowBatteryNotifications.suspend()
                self.updateStatusItem()
            }
            self.updateStatusPresentation() // Icon preference changes need no native query.
        }
    }

    func updateStatusItem() {
        guard !stopping else { return }
        let profile = currentTestProfile
        if profile != lastRequestedProfile {
            equalizerSettings.invalidate()
            lastAppliedSidetone.removeAll()
            latestDevices = []
            statusBatteryText = nil
            microphoneMuteStatuses = []
            telemetryFailures = []
            refreshFailure = nil
            commandFailure = nil
            notificationIssue = nil
            lowBatteryNotifications.suspend()
        }
        lastRequestedProfile = profile
        lastNotificationEnabled = AppDefaults.standard.bool(forKey: "notifyOnLowBattery")
        lastNotificationThreshold = lowBatteryThreshold
        updateStatusPresentation() // Preference feedback must not wait for HID.
        headsetController.refresh(testProfile: profile)
    }

    private func applyRefresh(_ result: Result<[HeadsetDevice], HeadsetFailure>) {
        guard !stopping else { return }
        // A profile-change refresh can still be queued behind this result.
        guard currentTestProfile == lastRequestedProfile else { updateStatusItem(); return }
        equalizerSettings.update(devices: headsetController.snapshot.devices ?? [],
                                 isFresh: headsetController.snapshotState == .fresh, testProfile: currentTestProfile)
        switch result {
        case .failure(let error):
            refreshFailure = error
            // Preserve useful cached devices, explicitly labeled as stale.
            latestDevices = headsetController.snapshot.devices?.map(\.menuDictionary)
            lowBatteryNotifications.suspend()
        case .success(let devices):
            refreshFailure = nil
            lastAppliedSidetone = lastAppliedSidetone.filter { target, applied in
                devices.contains {
                    $0.target == target && $0.sidetoneMode == applied.mode &&
                        $0.sidetone == nil && $0.capabilities.contains("CAP_SIDETONE")
                }
            }
            latestDevices = devices.map(\.menuDictionary)
            microphoneMuteStatuses = devices.map(\.microphoneMuted)
            telemetryFailures = devices.flatMap(\.failures)
            if let first = devices.first, case .success(let battery) = first.battery {
                statusBatteryText = battery.chargeText
            } else { statusBatteryText = nil }
            if headsetController.snapshotState == .fresh {
                lowBatteryNotifications.update(devices: devices, enabled: AppDefaults.standard.bool(forKey: "notifyOnLowBattery"),
                                               threshold: lowBatteryThreshold, testProfile: currentTestProfile)
            } else { lowBatteryNotifications.suspend() }
        }
        updateStatusPresentation()
    }

    private var feedbackMessages: [String] {
        [refreshFailure?.message, commandFailure, notificationFailure?.message].compactMap { $0 }
    }

    private func updateStatusPresentation() {
        guard !stopping else { return }
        // Also reject failures delivered before the queued defaults observer.
        if !AppDefaults.standard.bool(forKey: "notifyOnLowBattery") { notificationIssue = nil }
        let messages = feedbackMessages + telemetryFailures.map(\.message) + snapshotMessages
        let batteryText = headsetController.snapshotState == .fresh ? statusBatteryText : nil
        let icon = AppIconProvider.statusIcon(muteStatuses: headsetController.snapshotState == .fresh ? microphoneMuteStatuses : [],
                                             showMuted: AppDefaults.standard.bool(forKey: "showMicrophoneMuteIcon"))
        if icon != statusIcon || statusItem?.button?.image == nil {
            statusIcon = icon
            statusItem?.button?.image = AppIconProvider.image(for: icon)
        }
        statusTitle = (batteryText.map { " " + $0 } ?? "") + (messages.isEmpty ? "" : " ⚠︎")
        statusItem?.button?.title = statusTitle
        statusItem?.button?.toolTip = messages.isEmpty ? nil : messages.joined(separator: "\n")
        if let trackingMenu { rebuildMenu(trackingMenu) }
    }

    // Never join the HID thread or take a lock around native work on the main
    // actor. AppKit defers process exit until handles and HID have been closed.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        stop {
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        stop()
    }

    func stop(completion: @escaping () -> Void = {}) {
        if !stopping {
            stopping = true
            equalizerSettings.invalidate()
            equalizerSettings.onApply = nil
            lowBatteryNotifications.stop()
            lifecycleObserver.stop()
            statusUpdateTimer?.invalidate()
            statusUpdateTimer = nil
            NotificationCenter.default.removeObserver(self)
            appearanceObservation?.invalidate()
            appearanceObservation = nil
            trackingMenu?.cancelTracking()
            trackingMenu = nil
            statusMenu?.delegate = nil
            statusItem?.menu = nil
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            statusTitle = ""
            statusIcon = .headset
            microphoneMuteStatuses = []
            statusMenu = nil
            latestDevices = nil
            if notificationCenter?.delegate === self { notificationCenter?.delegate = nil }
            notificationCenter = nil
        }
        headsetController.stop(completion: completion)
    }

    private func formatTimeToEmpty(minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        if minutes < 60 { return " (\(NSLocalizedString("<1h", comment: "Battery time less than one hour")))" }
        return " (" + String(format: NSLocalizedString("%dh", comment: "Battery time in whole hours"), minutes / 60) + ")"
    }

    private func formatTimeToFull(minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        if minutes < 60 { return " (\(NSLocalizedString("<1h until full", comment: "Charging time less than one hour")))" }
        return " (" + String(format: NSLocalizedString("%dh until full", comment: "Charging time in whole hours"), minutes / 60) + ")"
    }

    private var inactiveTimeMinutesFromSettings: [Int] {
        AppDefaults.parseInactiveTimeOptions(AppDefaults.standard.string(forKey: "inactiveTimeOptions") ?? AppDefaults.inactiveTimeOptionsRaw)
    }

    private func inactiveTimeLabel(for minutes: Int) -> String {
        switch minutes {
        case 1:
            return NSLocalizedString("1 Minute", comment: "Inactive Time 1 minute option")
        case 2:
            return NSLocalizedString("2 Minutes", comment: "Inactive Time 2 minutes option")
        case 5:
            return NSLocalizedString("5 Minutes", comment: "Inactive Time 5 minutes option")
        case 10:
            return NSLocalizedString("10 Minutes", comment: "Inactive Time 10 minutes option")
        case 15:
            return NSLocalizedString("15 Minutes", comment: "Inactive Time 15 minutes option")
        case 30:
            return NSLocalizedString("30 Minutes", comment: "Inactive Time 30 minutes option")
        case 45:
            return NSLocalizedString("45 Minutes", comment: "Inactive Time 45 minutes option")
        case 60:
            return NSLocalizedString("60 Minutes", comment: "Inactive Time 60 minutes option")
        case 75:
            return NSLocalizedString("75 Minutes", comment: "Inactive Time 75 minutes option")
        case 90:
            return NSLocalizedString("90 Minutes", comment: "Inactive Time 90 minutes option")
        default:
            return "\(minutes)"
        }
    }

    private var snapshotMessages: [String] {
        let state = headsetController.snapshotState
        if state == .unobserved { return [NSLocalizedString("Checking devices…", comment: "Initial asynchronous discovery")] }
        guard state == .stale || (state == .failed && headsetController.snapshot.observedAt != nil) else { return [] }
        var messages = [NSLocalizedString("Device data may be out of date", comment: "Cached snapshot warning")]
        if let date = headsetController.snapshot.observedAt {
            let time = DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .medium)
            messages.append(String(format: NSLocalizedString("Last checked: %@", comment: "Time of cached device observation"), time))
        }
        return messages
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !stopping else { menu.removeAllItems(); return }
        if let lastRequestedProfile, lastRequestedProfile != currentTestProfile { updateStatusItem() }
        else { headsetController.refreshIfNeeded(testProfile: currentTestProfile, retryOnFailure: trackingMenu == nil && telemetryFailures.contains(where: \.isRetryableOnMenuOpen)) }
        rebuildMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) { if !stopping { trackingMenu = menu } }
    func menuDidClose(_ menu: NSMenu) { if trackingMenu === menu { trackingMenu = nil } }

    // Rendering is separate from refresh requests: a result may update an open
    // menu, but must never recursively schedule another native transaction.
    private var onOffOptions: [(String, Int)] {
        [(NSLocalizedString("Off", comment: "Control off"), 0), (NSLocalizedString("On", comment: "Control on"), 1)]
    }

    @discardableResult
    private func addChoiceMenu(to menu: NSMenu, title: String, options: [(String, Int)], action: Selector,
                               target: HeadsetTarget?, deviceName: String, selectedValue: Int? = nil,
                               selectedIndex: Int? = nil) -> NSMenu {
        let submenu = NSMenu(title: title)
        for (index, (optionTitle, value)) in options.enumerated() {
            let item = NSMenuItem(title: optionTitle, action: target == nil ? nil : action, keyEquivalent: "")
            item.target = self
            let isSelected = selectedIndex.map { $0 == index } ?? (selectedValue != nil && selectedValue == value)
            item.state = isSelected ? .on : .off
            item.representedObject = HeadsetMenuAction(target: target, value: value, deviceName: deviceName)
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.addItem(item)
        menu.setSubmenu(submenu, for: item)
        return submenu
    }

    private func addSidetoneMenu(to menu: NSMenu, title: String, target: HeadsetTarget?, deviceName: String,
                                 mode: HeadsetSidetoneMode, reading: Result<HeadsetSidetone, HeadsetFailure>?) {
        let submenu = NSMenu(title: title)
        let binary = mode == .onOff
        let presets = binary
            ? [(NSLocalizedString("Off", comment: "Sidetone off"), 0), (NSLocalizedString("On", comment: "Sidetone on"), 128)]
            : sidetoneLevelsFromSettings.filter { $0.1 != -1 }
        var menuTitle = title
        var selected: Int?
        switch reading {
        case .success(let status):
            selected = binary ? (status.level == 0 ? 0 : 1) : status.matchingPresetIndex(in: presets.map { $0.1 })
            if let selected {
                menuTitle = String(format: NSLocalizedString("Sidetone: %@", comment: "Sidetone current value"), presets[selected].0)
            } else {
                menuTitle = String(format: NSLocalizedString("Sidetone: %@", comment: "Sidetone current value"), status.levelText)
            }
        case .failure(let error):
            if binary {
                // Keep the switch submenu limited to its two actions.
                menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
            } else {
                submenu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
                submenu.addItem(.separator())
            }
        case nil:
            if let target, let level = lastAppliedSidetone[target]?.level {
                selected = presets.firstIndex { $0.1 == level }
            }
        }
        for (index, preset) in presets.enumerated() {
            let (label, level) = preset
            let item = NSMenuItem(title: label, action: target == nil ? nil : #selector(setSidetoneLevel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = HeadsetMenuAction(target: target, value: level, deviceName: deviceName, sidetoneMode: mode)
            if index == selected {
                if reading == nil {
                    item.state = .mixed
                    item.toolTip = String(format: NSLocalizedString("Last applied by this app: %@", comment: "Not device readback"), label)
                } else {
                    item.state = .on
                }
            }
            submenu.addItem(item)
        }
        let item = menu.addItem(withTitle: menuTitle, action: nil, keyEquivalent: "")
        menu.setSubmenu(submenu, for: item)
    }

    // Colors share the Lights submenu because choosing one also turns the lights
    // on. A device may report either capability without the other.
    private func addLightsMenu(to menu: NSMenu, title: String, capabilities: [String], target: HeadsetTarget?,
                               deviceName: String) {
        let submenu = NSMenu(title: title)
        if capabilities.contains("CAP_LIGHTS") {
            let lightsOptions = [
                (NSLocalizedString("Off", comment: "Lights off option"), 0),
                (NSLocalizedString("On", comment: "Lights on option"), 1)
            ]
            for (optionTitle, optionValue) in lightsOptions {
                let item = NSMenuItem(title: optionTitle, action: target == nil ? nil : #selector(setLights(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = HeadsetMenuAction(target: target, value: optionValue, deviceName: deviceName)
                submenu.addItem(item)
            }
        }
        if capabilities.contains("CAP_LIGHT_COLOR") {
            if submenu.numberOfItems > 0 { submenu.addItem(.separator()) }
            for color in lightColorsFromSettings {
                let item = NSMenuItem(title: color.hexString, action: target == nil ? nil : #selector(setLightColor(_:)), keyEquivalent: "")
                item.target = self
                item.image = lightColorSwatch(color)
                item.representedObject = HeadsetMenuAction(target: target, value: color.rgb, deviceName: deviceName)
                submenu.addItem(item)
            }
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.addItem(item)
        menu.setSubmenu(submenu, for: item)
    }

    private func lightColorSwatch(_ color: HeadsetLightColor) -> NSImage {
        let fill = color.nsColor
        return NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            // NSInsetRect, not insetBy: the build contract allows no direct CoreGraphics link.
            let path = NSBezierPath(roundedRect: NSInsetRect(rect, 0.5, 0.5), xRadius: 3, yRadius: 3)
            fill.setFill()
            path.fill()
            // The outline keeps white and black swatches visible in both menu appearances.
            NSColor.tertiaryLabelColor.setStroke()
            path.stroke()
            return true
        }
    }

    private func addEqualizerMenu(to menu: NSMenu, device: [String: Any], target: HeadsetTarget?, name: String,
                                  capabilities: [String]) {
        let hasCustom = capabilities.contains("CAP_EQUALIZER") || capabilities.contains("CAP_PARAMETRIC_EQUALIZER")
        let baseTitle = hasCustom ? NSLocalizedString("Equalizer", comment: "Equalizer menu")
            : NSLocalizedString("Equalizer Preset", comment: "Equalizer presets menu")
        let submenu = NSMenu(title: baseTitle)
        let metadata = device["equalizerPresets"] as? Result<[HeadsetEqualizerPreset], HeadsetFailure>
        let activeSelection: HeadsetEqualizerPresetSelection? = {
            if let reading = device["equalizerPreset"] as? Result<HeadsetEqualizerPresetSelection, HeadsetFailure>,
               case .success(let value) = reading {
                return value
            }
            return nil
        }()
        let fallbackNames = AppDefaults.standard.string(forKey: "equalizerPresets") ?? AppDefaults.equalizerPresets
        var menuTitle = baseTitle
        if case .success(let presets) = metadata, !presets.isEmpty {
            for preset in presets {
                let item = NSMenuItem(title: preset.name ?? AppDefaults.presetName(index: preset.index, fallbackNames: fallbackNames),
                                      action: target == nil ? nil : #selector(setEqualizerPreset(_:)), keyEquivalent: "")
                item.target = self
                if case .preset(let activeIndex) = activeSelection, activeIndex == preset.index {
                    item.state = .on
                }
                item.representedObject = HeadsetMenuAction(target: target, value: preset.index, deviceName: name)
                submenu.addItem(item)
            }
        } else if capabilities.contains("CAP_EQUALIZER_PRESET") {
            let message: String
            if case .failure(let error) = metadata { message = error.message }
            else { message = NSLocalizedString("Preset metadata unavailable", comment: "Missing preset indices") }
            submenu.addItem(withTitle: message, action: nil, keyEquivalent: "")
        }
        switch activeSelection {
        case .preset(let activeIndex):
            let activeLabel: String
            if case .success(let presets) = metadata,
               let preset = presets.first(where: { $0.index == activeIndex }) {
                activeLabel = preset.name ?? AppDefaults.presetName(index: activeIndex, fallbackNames: fallbackNames)
            } else {
                // Do not map configured fallback names onto indices absent from native metadata.
                activeLabel = "\(activeIndex)"
            }
            menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), baseTitle, activeLabel)
        case .custom:
            let customLabel = NSLocalizedString("Custom", comment: "Custom equalizer curve active")
            menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), baseTitle, customLabel)
        case nil:
            break
        }
        if hasCustom, let usbID = device["usbID"] as? HeadsetUSBID {
            let current = equalizerSettings.devices.first { $0.usbID == usbID }
            submenu.addItem(.separator())
            for kind in EqualizerKind.allCases where capabilities.contains(kind == .graphic ? "CAP_EQUALIZER" : "CAP_PARAMETRIC_EQUALIZER") {
                let title = kind == .graphic ? NSLocalizedString("Apply Saved Custom Curve", comment: "Apply graphic EQ")
                    : NSLocalizedString("Apply Saved Parametric EQ", comment: "Apply parametric EQ")
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let current, let target, let curve = equalizerSettings.savedCurve(for: current, kind: kind),
                   equalizerSettings.canApply(curve, to: target) {
                    item.action = #selector(applySavedEqualizer(_:))
                    item.target = self
                    item.representedObject = HeadsetEqualizerMenuAction(target: target, curve: curve)
                }
                submenu.addItem(item)
            }
            if let target, let selection = equalizerSettings.lastApplied[target] {
                let selectedName: String
                switch selection {
                case .preset(let index):
                    if case .success(let presets) = metadata, let preset = presets.first(where: { $0.index == index }) {
                        selectedName = preset.name ?? AppDefaults.presetName(index: index, fallbackNames: fallbackNames)
                    } else { selectedName = NSLocalizedString("Equalizer Preset", comment: "Preset selection") }
                case .curve(let curve): selectedName = curve.kind.title
                }
                submenu.addItem(withTitle: String(format: NSLocalizedString("Last applied by this app: %@", comment: "Not device readback"), selectedName), action: nil, keyEquivalent: "")
            }
            let edit = submenu.addItem(withTitle: NSLocalizedString("Edit Equalizer…", comment: "Open equalizer Settings"), action: #selector(editEqualizer(_:)), keyEquivalent: "")
            edit.target = self
            edit.representedObject = usbID
        }
        let item = menu.addItem(withTitle: menuTitle, action: nil, keyEquivalent: "")
        menu.setSubmenu(submenu, for: item)
    }

    func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard !stopping else { return }
        for message in snapshotMessages { menu.addItem(withTitle: message, action: nil, keyEquivalent: "") }
        for message in feedbackMessages { menu.addItem(withTitle: message, action: nil, keyEquivalent: "") }
        if refreshFailure != nil {
            let retry = menu.addItem(withTitle: NSLocalizedString("Retry refresh", comment: "Retry discovery after failure"), action: #selector(handleRefreshNotification), keyEquivalent: "")
            retry.target = self
        }
        guard let devices = latestDevices, !devices.isEmpty else {
            if headsetController.snapshotState == .empty {
                menu.addItem(withTitle: NSLocalizedString("No devices found", comment: "No devices found message"), action: nil, keyEquivalent: "")
            } else if headsetController.snapshot.observedAt != nil && refreshFailure == nil {
                menu.addItem(withTitle: NSLocalizedString("No devices in last check", comment: "Empty cached discovery"), action: nil, keyEquivalent: "")
            }
            menu.addItem(NSMenuItem.separator())
            if refreshFailure == nil {
                let refreshItem = menu.addItem(withTitle: NSLocalizedString("Refresh", comment: "Refresh menu item"), action: #selector(handleRefreshNotification), keyEquivalent: "r")
                refreshItem.target = self
            }
            menu.addItem(withTitle: NSLocalizedString("Settings...", comment: "Settings menu item"), action: #selector(openSettings), keyEquivalent: "s")
            menu.addItem(withTitle: NSLocalizedString("Quit", comment: "Quit menu item"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            return
        }
        for (idx, device) in devices.enumerated() {
            let controlTarget = device["control_target"] as? HeadsetTarget
            let deviceName = device["device"] as? String ?? NSLocalizedString("Unknown Device", comment: "Unknown device fallback")
            let vendor = device["vendor"] as? String ?? NSLocalizedString("Unknown Vendor", comment: "Unknown vendor fallback")
            let product = device["product"] as? String ?? NSLocalizedString("Unknown Product", comment: "Unknown product fallback")
            menu.addItem(withTitle: String(format: "%@: %@", NSLocalizedString("Device", comment: "Device label"), deviceName), action: nil, keyEquivalent: "")
            menu.addItem(withTitle: String(format: "%@: %@", NSLocalizedString("Vendor", comment: "Vendor label"), vendor), action: nil, keyEquivalent: "")
            menu.addItem(withTitle: String(format: "%@: %@", NSLocalizedString("Product", comment: "Product label"), product), action: nil, keyEquivalent: "")
            if let battery = device["battery"] as? Result<HeadsetBattery, HeadsetFailure> {
                switch battery {
                case .success(let value):
                    let time = value.status == .charging
                        ? formatTimeToFull(minutes: value.timeToFull)
                        : formatTimeToEmpty(minutes: value.timeToEmpty)
                    let suffix = value.percentage != nil ? time ?? "" : ""
                    menu.addItem(withTitle: "\(NSLocalizedString("Battery", comment: "Battery label")): \(value.chargeText ?? value.statusText)\(suffix)", action: nil, keyEquivalent: "")
                case .failure(let error): menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
                }
            }
            if let chatmix = device["chatmix"] as? Result<Int, HeadsetFailure> {
                switch chatmix {
                case .success(let level): menu.addItem(withTitle: "\(NSLocalizedString("Chatmix", comment: "Chatmix label")): \(level)", action: nil, keyEquivalent: "")
                case .failure(let error): menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
                }
            }
            if let mute = device["microphoneMuted"] as? Result<Bool, HeadsetFailure> {
                switch mute {
                case .success(let muted):
                    let state = muted ? NSLocalizedString("Muted", comment: "Microphone muted state") : NSLocalizedString("On", comment: "Microphone on state")
                    menu.addItem(withTitle: String(format: NSLocalizedString("Microphone: %@", comment: "Microphone mute status"), state), action: nil, keyEquivalent: "")
                case .failure(let error): menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
                }
            }
            if let attachment = device["microphoneAttached"] as? Result<Bool, HeadsetFailure> {
                switch attachment {
                case .success(let attached):
                    let state = attached ? NSLocalizedString("Attached", comment: "Boom microphone attached state") : NSLocalizedString("Detached", comment: "Boom microphone detached state")
                    menu.addItem(withTitle: String(format: NSLocalizedString("Boom mic: %@", comment: "Boom microphone attachment status"), state), action: nil, keyEquivalent: "")
                case .failure(let error): menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "")
                }
            }
            // Add menu items for selected capabilities
            if let capabilities = device["capabilities"] as? [String] {
                if controlTarget == nil && !capabilities.isEmpty {
                    menu.addItem(withTitle: NSLocalizedString("Controls unavailable: device connection is not unique", comment: "Cannot safely select a USB attachment"), action: nil, keyEquivalent: "")
                }
                let capabilityMap: [(String, String)] = [
                    ("CAP_HEADSET_VOLUME", NSLocalizedString("Headset volume", comment: "Headset hardware volume capability")),
                    ("CAP_ANC", NSLocalizedString("Noise cancelling", comment: "Active noise cancelling capability")),
                    ("CAP_BT_CALL_VOLUME", NSLocalizedString("Bluetooth Call Volume", comment: "Bluetooth call volume capability")),
                    ("CAP_BT_WHEN_POWERED_ON", NSLocalizedString("Bluetooth on at Power-On", comment: "Bluetooth power-on capability")),
                    ("CAP_MICROPHONE_MUTE_LED_BRIGHTNESS", NSLocalizedString("Mic Mute LED Brightness", comment: "Microphone mute LED capability")),
                    ("CAP_VOLUME_LIMITER", NSLocalizedString("Volume Limiter", comment: "Volume limiter capability")),
                    ("CAP_NOISE_FILTER", NSLocalizedString("Microphone Noise Filter", comment: "Microphone noise filter capability")),
                    ("CAP_MICROPHONE_VOLUME", NSLocalizedString("Microphone Volume", comment: "Microphone volume capability")),
                    ("CAP_SIDETONE", NSLocalizedString("Sidetone", comment: "Sidetone capability")),
                    ("CAP_LIGHTS", NSLocalizedString("Lights", comment: "Lights capability")),
                    ("CAP_INACTIVE_TIME", NSLocalizedString("Inactive Time", comment: "Inactive Time capability")),
                    ("CAP_VOICE_PROMPTS", NSLocalizedString("Voice Prompts", comment: "Voice Prompts capability")),
                    ("CAP_ROTATE_TO_MUTE", NSLocalizedString("Rotate to Mute", comment: "Rotate to Mute capability")),
                    ("CAP_EQUALIZER_PRESET", NSLocalizedString("Equalizer Preset", comment: "Equalizer Preset capability"))
                ]
                for (cap, title) in capabilityMap {
                    if capabilities.contains(cap) || (cap == "CAP_EQUALIZER_PRESET" && (capabilities.contains("CAP_EQUALIZER") || capabilities.contains("CAP_PARAMETRIC_EQUALIZER")))
                        || (cap == "CAP_LIGHTS" && capabilities.contains("CAP_LIGHT_COLOR")) {
                        switch cap {
                        case "CAP_HEADSET_VOLUME":
                            let reading = device["headsetVolume"] as? Result<HeadsetVolume, HeadsetFailure>
                            let current: HeadsetVolume?
                            if case .success(let volume) = reading { current = volume } else { current = nil }
                            let presets = headsetVolumeLevelsFromSettings
                            let matchedIndex = current?.matchingPresetIndex(in: presets.map { $0.1 })
                            let menuTitle: String
                            if let current, matchedIndex == nil {
                                menuTitle = String(format: NSLocalizedString("Headset volume: %@", comment: "Hardware volume between configured presets"), current.levelText)
                            } else { menuTitle = title }
                            let submenu = addChoiceMenu(to: menu, title: menuTitle, options: presets,
                                                        action: #selector(setHeadsetVolume(_:)), target: controlTarget, deviceName: deviceName)
                            for (index, item) in submenu.items.enumerated() {
                                item.state = index == matchedIndex ? .on : .off
                            }
                            if case .failure(let error) = reading {
                                submenu.insertItem(.separator(), at: 0)
                                submenu.insertItem(withTitle: error.message, action: nil, keyEquivalent: "", at: 0)
                            }
                        case "CAP_ANC":
                            let options = [(NSLocalizedString("Off", comment: "Noise cancelling off"), 0),
                                           (NSLocalizedString("Noise cancelling", comment: "Noise cancelling mode"), 1),
                                           (NSLocalizedString("Ambient sound", comment: "Ambient sound mode"), 2)]
                            addChoiceMenu(to: menu, title: title, options: options,
                                          action: #selector(setANC(_:)), target: controlTarget, deviceName: deviceName)
                        case "CAP_BT_CALL_VOLUME":
                            addChoiceMenu(to: menu, title: title, options: bluetoothCallVolumeLevelsFromSettings,
                                          action: #selector(setBluetoothCallVolume(_:)), target: controlTarget, deviceName: deviceName)
                        case "CAP_BT_WHEN_POWERED_ON":
                            addChoiceMenu(to: menu, title: title, options: onOffOptions,
                                          action: #selector(setBluetoothWhenPoweredOn(_:)), target: controlTarget, deviceName: deviceName)
                        case "CAP_MICROPHONE_MUTE_LED_BRIGHTNESS":
                            let options = [(NSLocalizedString("Off", comment: "Mute LED off"), 0),
                                           (NSLocalizedString("Low", comment: "Low mute LED brightness"), 1),
                                           (NSLocalizedString("Medium", comment: "Medium mute LED brightness"), 2),
                                           (NSLocalizedString("High", comment: "High mute LED brightness"), 3)]
                            var menuTitle = title
                            var selectedValue: Int?
                            if let reading = device["micMuteLedBrightness"] as? Result<Int, HeadsetFailure>,
                               case .success(let level) = reading {
                                selectedValue = level
                                if let label = options.first(where: { $0.1 == level })?.0 {
                                    menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), title, label)
                                }
                            }
                            addChoiceMenu(to: menu, title: menuTitle, options: options,
                                          action: #selector(setMicrophoneMuteLedBrightness(_:)), target: controlTarget, deviceName: deviceName,
                                          selectedValue: selectedValue)
                        case "CAP_VOLUME_LIMITER":
                            var menuTitle = title
                            var selectedValue: Int?
                            if let reading = device["volumeLimiter"] as? Result<Bool, HeadsetFailure>,
                               case .success(let enabled) = reading {
                                let state = enabled ? NSLocalizedString("On", comment: "Control on") : NSLocalizedString("Off", comment: "Control off")
                                menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), title, state)
                                selectedValue = enabled ? 1 : 0
                            }
                            addChoiceMenu(to: menu, title: menuTitle, options: onOffOptions,
                                          action: #selector(setVolumeLimiter(_:)), target: controlTarget, deviceName: deviceName,
                                          selectedValue: selectedValue)
                        case "CAP_NOISE_FILTER":
                            let options = [(NSLocalizedString("Off", comment: "Noise filter off"), 0),
                                           (NSLocalizedString("Low", comment: "Low noise filtering"), 1),
                                           (NSLocalizedString("High", comment: "High noise filtering"), 2)]
                            addChoiceMenu(to: menu, title: title, options: options,
                                          action: #selector(setNoiseFilter(_:)), target: controlTarget, deviceName: deviceName)
                        case "CAP_MICROPHONE_VOLUME":
                            let options = microphoneVolumeLevelsFromSettings
                            var menuTitle = title
                            var selectedIndex: Int?
                            if let reading = device["microphoneVolume"] as? Result<Int, HeadsetFailure>,
                               case .success(let volume) = reading {
                                // HeadsetControl reports microphone volume on a 0...128 scale,
                                // while Nova 5 quantizes it into 16 steps (volume / 8, capped at 15).
                                // Exact match always wins; otherwise match by that quantized step,
                                // picking the first configured preset on collision.
                                let step = min(max(volume, 0) / 8, 15)
                                if let index = options.firstIndex(where: { $0.1 == volume })
                                    ?? options.firstIndex(where: { min(max($0.1, 0) / 8, 15) == step }) {
                                    selectedIndex = index
                                    menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), title, options[index].0)
                                } else {
                                    let formattedLevel = String(format: NSLocalizedString("%d/128", comment: "Level out of 128"), volume)
                                    menuTitle = String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), title, formattedLevel)
                                }
                            }
                            addChoiceMenu(to: menu, title: menuTitle, options: options,
                                          action: #selector(setMicrophoneVolume(_:)), target: controlTarget, deviceName: deviceName,
                                          selectedIndex: selectedIndex)
                        case "CAP_SIDETONE":
                            addSidetoneMenu(to: menu, title: title, target: controlTarget, deviceName: deviceName,
                                            mode: device["sidetoneMode"] as? HeadsetSidetoneMode ?? .unknown,
                                            reading: device["sidetone"] as? Result<HeadsetSidetone, HeadsetFailure>)
                        case "CAP_LIGHTS":
                            addLightsMenu(to: menu, title: title, capabilities: capabilities, target: controlTarget, deviceName: deviceName)
                        case "CAP_VOICE_PROMPTS":
                            let voicePromptsMenu = NSMenu(title: NSLocalizedString("Voice Prompts", comment: "Voice Prompts capability"))
                            let voicePromptsOptions = [
                                (NSLocalizedString("Off", comment: "Voice Prompts off option"), 0),
                                (NSLocalizedString("On", comment: "Voice Prompts on option"), 1)
                            ]
                            for (optionTitle, optionValue) in voicePromptsOptions {
                                let item = NSMenuItem(title: optionTitle, action: #selector(setVoicePrompts(_:)), keyEquivalent: "")
                                item.target = self
                                item.representedObject = HeadsetMenuAction(target: controlTarget, value: optionValue, deviceName: deviceName)
                                if controlTarget == nil { item.action = nil }
                                voicePromptsMenu.addItem(item)
                            }
                            let voicePromptsMenuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                            menu.addItem(voicePromptsMenuItem)
                            menu.setSubmenu(voicePromptsMenu, for: voicePromptsMenuItem)
                        case "CAP_ROTATE_TO_MUTE":
                            let rotateToMuteMenu = NSMenu(title: NSLocalizedString("Rotate to Mute", comment: "Rotate to Mute capability"))
                            let rotateToMuteOptions = [
                                (NSLocalizedString("Off", comment: "Rotate to Mute off option"), 0),
                                (NSLocalizedString("On", comment: "Rotate to Mute on option"), 1)
                            ]
                            for (optionTitle, optionValue) in rotateToMuteOptions {
                                let item = NSMenuItem(title: optionTitle, action: #selector(setRotateToMute(_:)), keyEquivalent: "")
                                item.target = self
                                item.representedObject = HeadsetMenuAction(target: controlTarget, value: optionValue, deviceName: deviceName)
                                if controlTarget == nil { item.action = nil }
                                rotateToMuteMenu.addItem(item)
                            }
                            let rotateToMuteMenuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                            menu.addItem(rotateToMuteMenuItem)
                            menu.setSubmenu(rotateToMuteMenu, for: rotateToMuteMenuItem)
                        case "CAP_INACTIVE_TIME":
                            let inactiveTimeMenu = NSMenu(title: NSLocalizedString("Inactive Time", comment: "Inactive Time capability"))
                            let selectedMinutes = inactiveTimeMinutesFromSettings
                            let currentMinutes: Int? = {
                                if let reading = device["inactiveTime"] as? Result<Int, HeadsetFailure>,
                                   case .success(let value) = reading { return value }
                                return nil
                            }()
                            let inactiveOptions = [(NSLocalizedString("Off", comment: "Inactive Time off option"), 0)] + selectedMinutes.map {
                                (inactiveTimeLabel(for: $0), $0)
                            }
                            for (optionTitle, optionValue) in inactiveOptions {
                                let item = NSMenuItem(title: optionTitle, action: #selector(setInactiveTime(_:)), keyEquivalent: "")
                                item.target = self
                                item.state = (currentMinutes == optionValue) ? .on : .off
                                item.representedObject = HeadsetMenuAction(target: controlTarget, value: optionValue, deviceName: deviceName)
                                if controlTarget == nil { item.action = nil }
                                inactiveTimeMenu.addItem(item)
                            }
                            let menuTitle: String = {
                                guard let currentMinutes else { return title }
                                let label = currentMinutes == 0 ? NSLocalizedString("Off", comment: "Inactive Time off option") : inactiveTimeLabel(for: currentMinutes)
                                return String(format: NSLocalizedString("%@: %@", comment: "Setting title and current value"), title, label)
                            }()
                            let inactiveTimeMenuItem = NSMenuItem(title: menuTitle, action: nil, keyEquivalent: "")
                            menu.addItem(inactiveTimeMenuItem)
                            menu.setSubmenu(inactiveTimeMenu, for: inactiveTimeMenuItem)
                        case "CAP_EQUALIZER_PRESET":
                            addEqualizerMenu(to: menu, device: device, target: controlTarget, name: deviceName, capabilities: capabilities)
                        default:
                            print("Unhandled capability: \(cap)")
                        }
                    }
                }
            }

            if idx < devices.count - 1 {
                menu.addItem(NSMenuItem.separator())
            }
        }
        menu.addItem(NSMenuItem.separator())
        if refreshFailure == nil {
            let refreshItem = menu.addItem(withTitle: NSLocalizedString("Refresh", comment: "Refresh menu item"), action: #selector(handleRefreshNotification), keyEquivalent: "r")
            refreshItem.target = self
        }
        menu.addItem(withTitle: NSLocalizedString("Settings...", comment: "Settings menu item"), action: #selector(openSettings), keyEquivalent: "s")
        menu.addItem(withTitle: NSLocalizedString("Quit", comment: "Quit menu item"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func openSettings() {
        guard !stopping, let settingsItem = NSApp.mainMenu?.items.first?.submenu?.items.first(where: {
            $0.keyEquivalent == "," && $0.keyEquivalentModifierMask.contains(.command)
        }), let action = settingsItem.action else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopping else { return }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.sendAction(action, to: settingsItem.target, from: settingsItem)
        }
    }

    // UNUserNotificationCenterDelegate: Show notifications when app is in foreground
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async { [weak self] in
            completionHandler(self?.stopping == false ? [.banner, .sound, .badge, .list] : [])
        }
    }
}
