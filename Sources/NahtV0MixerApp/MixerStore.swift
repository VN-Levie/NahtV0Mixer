import AppKit
import Combine
import CoreAudio
import AudioRouting
import MixerCore

struct MixerApplication: Identifiable, Equatable {
    let id: String
    let name: String
    let bundleURL: URL?
    var volume: Double
    var isMuted: Bool
    var isActive: Bool
    var isProcessing: Bool
    var error: String?
}

struct RouteRequest: Equatable {
    let processIDs: [UInt32]
    let outputID: UInt32
    let sampleRate: Double
    let gain: Float
    var sourceIsActive = true
    func sameConfiguration(as other: Self) -> Bool {
        processIDs == other.processIDs && outputID == other.outputID && sampleRate == other.sampleRate
    }
}

protocol MixerAudioRoute: AnyObject {
    var hasRenderFailure: Bool { get }
    var configurationIsCurrent: Bool { get }
    var processedFrameCount: UInt64 { get }
    func setGain(_ gain: Float)
    func stop()
}
extension ProcessAudioRoute: MixerAudioRoute {}

struct MixerVolumeIO {
    let read: (UInt32) -> Double?
    let write: (Double, UInt32) throws -> Void

    static let live = MixerVolumeIO(
        read: { AudioCatalog.volume(of: $0) },
        write: { try AudioCatalog.setVolume($0, of: $1) })
}

/// All graph mutations run in order; the render callback reads only the C control state.
final class RouteController {
    private let queue = DispatchQueue(label: "com.levie.NahtV0Mixer.routes", qos: .userInitiated)
    private let generationLock = NSLock()
    private var generation = 0
    private var routes: [String: (route: any MixerAudioRoute, request: RouteRequest, frames: UInt64, progressAt: TimeInterval)] = [:]
    private var failures: [String: (RouteRequest, String)] = [:]
    private let makeRoute: (RouteRequest) throws -> any MixerAudioRoute
    private let now: () -> TimeInterval
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         makeRoute: @escaping (RouteRequest) throws -> any MixerAudioRoute = {
        try ProcessAudioRoute(processObjectIDs: $0.processIDs, outputDeviceID: $0.outputID, gain: $0.gain)
    }) { self.makeRoute = makeRoute; self.now = now }
    private func nextGeneration() -> Int {
        generationLock.lock(); defer { generationLock.unlock() }
        generation += 1; return generation
    }
    private func isCurrent(_ value: Int) -> Bool {
        generationLock.lock(); defer { generationLock.unlock() }
        return value == generation
    }
    func apply(_ requests: [String: RouteRequest], retry: Bool = false,
               completion: @escaping (Set<String>, [String: String]) -> Void) {
        let version = nextGeneration()
        queue.async { [self] in
            guard isCurrent(version) else { return }
            if retry { failures.removeAll() }
            for id in Array(routes.keys) where requests[id] == nil {
                routes.removeValue(forKey: id)?.route.stop()
            }
            failures = failures.filter { requests[$0.key] != nil }
            for (id, request) in requests {
                guard isCurrent(version) else { return }
                if var state = routes[id] {
                    let route = state.route, previous = state.request
                    if !request.sameConfiguration(as: previous) {
                        route.stop(); routes.removeValue(forKey: id)
                    } else if route.hasRenderFailure || !route.configurationIsCurrent {
                        route.stop(); routes.removeValue(forKey: id)
                        failures[id] = (request, "Audio format changed. Reset this app or toggle the mixer to retry.")
                        continue
                    } else {
                        let frames = route.processedFrameCount
                        if frames != state.frames || !request.sourceIsActive || !previous.sourceIsActive {
                            state.progressAt = now()
                        } else if now() - state.progressAt >= 4 {
                            route.stop(); routes.removeValue(forKey: id)
                            failures[id] = (request, "No audio frames arrived. Check system audio access and toggle the mixer to retry.")
                            continue
                        }
                        state.frames = frames; state.request = request
                        route.setGain(request.gain); routes[id] = state; continue
                    }
                }
                if failures[id]?.0 == request { continue }
                failures.removeValue(forKey: id)
                do {
                    let route = try makeRoute(request)
                    guard isCurrent(version) else { route.stop(); return }
                    routes[id] = (route, request, route.processedFrameCount, now())
                } catch { failures[id] = (request, error.localizedDescription) }
            }
            let controlled = Set(routes.filter { $0.value.route.processedFrameCount > 0 }.keys)
            let errors = failures.mapValues { $0.1 }
            DispatchQueue.main.async { [self] in
                guard isCurrent(version) else { return }
                completion(controlled, errors)
            }
        }
    }
    func stopAll() {
        _ = nextGeneration()
        queue.sync {
            routes.values.forEach { $0.route.stop() }
            routes.removeAll(); failures.removeAll()
        }
    }
}

@MainActor final class MixerStore: ObservableObject {
    static let shared = MixerStore()
    @Published private(set) var applications: [MixerApplication] = []
    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var selectedOutputID: UInt32 = 0
    @Published private(set) var systemVolume: Double?
    @Published private(set) var systemMuted: Bool?
    @Published private(set) var isMixerEnabled = false
    @Published private(set) var isBusy = false
    @Published private(set) var lastError: String?
    private let preferences: MixerPreferences
    private let defaults: UserDefaults
    private let volumeIO: MixerVolumeIO
    private let controller = RouteController()
    private var sources: [AudioApplicationSource] = []
    private var sessionLevels: [String: ApplicationLevel] = [:]
    private var controlled: Set<String> = []
    private var routeErrors: [String: String] = [:]
    private var timer: Timer?
    private var notifications: [NSObjectProtocol] = []
    private struct AudioListener {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var audioListeners: [AudioListener] = []
    private var outputListeners: [AudioListener] = []
    private var observedOutputID: UInt32?
    private var refreshQueued = false
    private var monitoring = false
    private var applyingRoutes = false
    private var refreshAfterApply = false
    private var refreshInterval: TimeInterval?
    private var suspended = false
    private var stopped = false

    init(defaults: UserDefaults = .standard, volumeIO: MixerVolumeIO = .live, initialOutputID: UInt32 = 0) {
        self.defaults = defaults
        self.volumeIO = volumeIO
        preferences = MixerPreferences(defaults: defaults)
        selectedOutputID = initialOutputID
        // A fresh installation starts in bypass. Restore only the user's saved
        // explicit choice on later launches, including after app updates.
        isMixerEnabled = defaults.bool(forKey: "perAppMixerEnabled")
    }
    func start() {
        guard !monitoring else { return }
        monitoring = true
        stopped = false
        observeSystemAudioChanges()
        let center = NSWorkspace.shared.notificationCenter
        notifications.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        })
        notifications.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        })
        refresh()
        notifications.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.suspended = true; self?.stopRouting(); self?.publishApplications()
            }
        })
        notifications.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.suspended = false; self?.refresh() }
        })
    }
    func refresh() { refreshCatalog(notification: false) }

    private func refreshCatalog(notification: Bool) {
        guard !stopped, !suspended else { return }
        // Creating our own aggregate device also triggers a device-list event.
        // Do not supersede an in-flight start with a redundant graph update.
        if applyingRoutes {
            refreshAfterApply = true
            return
        }
        do {
            let devices = try AudioCatalog.outputDevices()
            let outputID = try AudioCatalog.defaultOutputID()
            let volume = AudioCatalog.volume(of: outputID)
            let muted = AudioCatalog.muted(outputID)
            let applications = try AudioCatalog.applications()
            let changed = outputDevices != devices || selectedOutputID != outputID || sources != applications
            if outputDevices != devices { outputDevices = devices }
            if selectedOutputID != outputID { selectedOutputID = outputID }
            if systemVolume != volume { systemVolume = volume }
            if systemMuted != muted { systemMuted = muted }
            if sources != applications {
                sources = applications
                let sourceIDs = Set(applications.map(\.id))
                sessionLevels = sessionLevels.filter { sourceIDs.contains($0.key) }
                publishApplications()
            }
            observeOutputChanges(outputID)
            // The periodic active check also detects stalled sound and format changes.
            if (changed || !notification) && (isMixerEnabled || !controlled.isEmpty || !routeErrors.isEmpty) {
                reconcile()
            }
            updateRefreshTimer()
        } catch {
            let message = error.localizedDescription
            if lastError != message { lastError = message }
            stopRouting(); publishApplications(); updateRefreshTimer()
        }
    }
    func shutdown() {
        stopped = true
        monitoring = false
        timer?.invalidate(); timer = nil
        refreshInterval = nil
        notifications.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; notifications.removeAll()
        for listener in audioListeners { remove(listener) }
        audioListeners.removeAll()
        for listener in outputListeners { remove(listener) }
        outputListeners.removeAll()
        observedOutputID = nil
        stopRouting()
    }
    private func stopRouting() {
        applyingRoutes = false
        refreshAfterApply = false
        controller.stopAll()
        controlled.removeAll()
        if isBusy { isBusy = false }
    }
    func setMixerEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: "perAppMixerEnabled")
        if isMixerEnabled != enabled { isMixerEnabled = enabled }
        if lastError != nil { lastError = nil }
        if !isBusy { isBusy = true }
        reconcile(retry: true)
        updateRefreshTimer()
    }
    private func level(_ id: String) -> ApplicationLevel { sessionLevels[id] ?? preferences.level(for: id) }
    private func save(_ level: ApplicationLevel, id: String) {
        if id.hasPrefix("process:") { sessionLevels[id] = level }
        else { preferences.set(level, for: id) }
        // Widget replies must wait for the route queue to accept the gain/mute
        // change and report any setup failure, just like the mixer on/off action.
        if lastError != nil { lastError = nil }
        if !isBusy { isBusy = true }
        publishApplications(); reconcile()
    }
    func setVolume(_ value: Double, for id: String) {
        let old = level(id)
        save(ApplicationLevel(volume: value, muted: old.muted), id: id)
    }
    func setMuted(_ muted: Bool, for id: String) {
        save(ApplicationLevel(volume: level(id).volume, muted: muted), id: id)
    }
    func resetApplication(_ id: String) {
        preferences.remove(id); sessionLevels.removeValue(forKey: id)
        routeErrors.removeValue(forKey: id); publishApplications(); reconcile(retry: true)
    }
    func setSystemVolume(_ value: Double) {
        guard value.isFinite else {
            lastError = "Device volume is unavailable."
            return
        }
        let clampedValue = min(max(value, 0), 1)
        do {
            try volumeIO.write(clampedValue, selectedOutputID)
            let updated = volumeIO.read(selectedOutputID)
            if systemVolume != updated { systemVolume = updated }
            if lastError != nil { lastError = nil }
        } catch {
            let message = error.localizedDescription
            if lastError != message { lastError = message }
        }
    }
    func setSystemMuted(_ value: Bool) {
        do {
            try AudioCatalog.setMuted(value, of: selectedOutputID)
            if lastError != nil { lastError = nil }
            refresh()
        } catch {
            let message = error.localizedDescription
            if lastError != message { lastError = message }
            refresh()
        }
    }
    func selectOutput(_ id: UInt32) {
        stopRouting()
        do {
            try AudioCatalog.selectOutput(id)
            if lastError != nil { lastError = nil }
            refresh()
        } catch {
            let message = error.localizedDescription
            if lastError != message { lastError = message }
            refresh()
        }
    }
    private func publishApplications() {
        let updated = sources.filter { $0.isActive || controlled.contains($0.id) || level($0.id).needsProcessing }.map { source in
            let saved = level(source.id)
            return MixerApplication(id: source.id, name: source.name, bundleURL: source.bundleURL,
                                    volume: saved.volume, isMuted: saved.muted, isActive: source.isActive,
                                    isProcessing: controlled.contains(source.id), error: routeErrors[source.id])
        }
        if applications != updated { applications = updated }
    }
    private func reconcile(retry: Bool = false) {
        var requests: [String: RouteRequest] = [:]
        var unavailable: [String: String] = [:]
        if isMixerEnabled && !suspended, let output = outputDevices.first(where: { $0.id == selectedOutputID }) {
            for source in sources where level(source.id).needsProcessing {
                // A live route can make its source temporarily report no default output.
                guard source.isActive || controlled.contains(source.id) else { continue }
                guard source.outputDeviceIDs.isEmpty || source.outputDeviceIDs.contains(output.id) || controlled.contains(source.id) else {
                    unavailable[source.id] = "This app is playing on another output device."; continue
                }
                requests[source.id] = RouteRequest(processIDs: source.processObjectIDs, outputID: output.id,
                                                   sampleRate: output.sampleRate, gain: level(source.id).gain,
                                                   sourceIsActive: source.isActive)
            }
        }
        applyingRoutes = true
        controller.apply(requests, retry: retry) { [weak self] active, errors in
            guard let self, !self.stopped else { return }
            self.applyingRoutes = false
            if self.refreshAfterApply {
                self.refreshAfterApply = false
                self.scheduleRefresh()
            }
            self.controlled = active
            self.routeErrors = unavailable.merging(errors) { _, new in new }
            if self.isBusy { self.isBusy = false }
            self.publishApplications()
            self.updateRefreshTimer()
        }
    }

    private func scheduleRefresh() {
        guard !stopped, !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refreshQueued = false
                self.refreshCatalog(notification: true)
            }
        }
    }

    /// Core Audio notifications cover device and application start/stop
    /// changes. Keep a slower poll as a recovery path for missed notifications.
    private func observeSystemAudioChanges() {
        for selector in [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyProcessObjectList
        ] {
            observe(AudioObjectID(kAudioObjectSystemObject), selector: selector, into: &audioListeners)
        }
    }

    private func observeOutputChanges(_ id: UInt32) {
        guard observedOutputID != id else { return }
        for listener in outputListeners { remove(listener) }
        outputListeners.removeAll()
        observedOutputID = id
        guard id != 0 else { return }
        observe(AudioObjectID(id), selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, into: &outputListeners)
        observe(AudioObjectID(id), selector: kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, into: &outputListeners)
    }

    private func observe(_ object: AudioObjectID, selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        into listeners: inout [AudioListener]) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.monitoring, !self.suspended else { return }
                if selector == kAudioDevicePropertyVolumeScalar || selector == kAudioDevicePropertyMute {
                    guard self.selectedOutputID == object else { return }
                    let volume = AudioCatalog.volume(of: object)
                    let muted = AudioCatalog.muted(object)
                    if self.systemVolume != volume { self.systemVolume = volume }
                    if self.systemMuted != muted { self.systemMuted = muted }
                } else {
                    self.scheduleRefresh()
                }
            }
        }
        guard AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr else { return }
        listeners.append(AudioListener(object: object, address: address, block: block))
    }

    private func remove(_ listener: AudioListener) {
        var address = listener.address
        AudioObjectRemovePropertyListenerBlock(listener.object, &address, .main, listener.block)
    }

    private func updateRefreshTimer() {
        guard monitoring, !stopped else { return }
        let interval: TimeInterval = (isMixerEnabled || !controlled.isEmpty) ? 2 : 5
        guard refreshInterval != interval else { return }
        timer?.invalidate()
        refreshInterval = interval
        let sampler = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        sampler.tolerance = min(0.5, interval * 0.1)
        RunLoop.main.add(sampler, forMode: .common)
        timer = sampler
    }
}
