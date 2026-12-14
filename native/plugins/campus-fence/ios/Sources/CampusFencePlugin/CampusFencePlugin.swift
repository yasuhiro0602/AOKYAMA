import Capacitor
import CoreLocation
import Foundation
import UIKit

/// CampusFence — geofence wake-up for the Mikata auto-attendance feature.
///
/// Design (2026-12-08, replaces the continuous background watcher on iOS):
/// - The JS side registers a few generous CLCircularRegions ("fences")
///   covering the campus. Region monitoring is done by iOS itself, so no
///   location updates run while the app is in the background and the iOS
///   location arrow does NOT stay lit.
/// - When the device enters a fence, iOS wakes (or relaunches, if the app
///   was terminated) the app; this plugin then takes ONE one-shot fix via
///   `requestLocation()` and hands it to JS as a `fenceEnter` event. The JS
///   side runs the exact same precise judgement (`geoOnCampusAt`) and
///   attendance gate as the foreground path, so the generous fence radius
///   never decides attendance by itself.
/// - Coordinates are used for that single judgement only. Until the JS
///   side collects them, pending fixes are buffered on-device in
///   UserDefaults (master55; capped at 20) so an entry taken while the
///   app was terminated is not lost; they are never sent anywhere and
///   are cleared as soon as JS drains them.
/// - `startUpdatingLocation` is never called anywhere in this plugin.
/// - `requestCurrentFix` (master38, 2026-12-10) lets JS ask for the
///   same one-shot fix on demand — used when the map tab opens, so an
///   off-campus user (for whom no fence entry can ever fire) still
///   gets a real position for the map's status line instead of
///   "not acquired" forever. The fix is resolved to the waiting call
///   AND delivered through the normal fenceEnter path, so the JS
///   judgement is identical.
///
/// Terminated-app relaunch: region definitions + the enabled flag are kept
/// in UserDefaults. On `load()` (which also runs when iOS relaunches the
/// app for a region event) monitoring is restored and `requestState` is
/// asked for each region; an `.inside` answer is treated as an entry, the
/// resulting fix is buffered, and the JS side drains it via
/// `getPendingFixes()` right after its boot-time `registerFences` call.
///
/// master56 additions:
/// - Significant Location Change monitoring runs alongside the regions
///   (same enabled flag / persistence). It is a second wake-up source:
///   with Always authorization iOS MAY relaunch a terminated app on a
///   significant move — Apple does not guarantee relaunch after a
///   swipe force-quit, so SLC only improves the odds. Its fixes enter
///   the exact same delivery path (regionId "slc") and are judged by
///   the JS presence journal with their own accuracy and timestamp.
/// - `checkCurrentPresence` is the reliable floor: JS calls it once
///   per launch, it re-asks `requestState` for every region, and an
///   `.inside` answer takes the normal entry path. Presence evidence
///   is stamped with the fix's own time and is never backdated.
@objc(CampusFencePlugin)
public class CampusFencePlugin: CAPPlugin, CAPBridgedPlugin, CLLocationManagerDelegate {
    public let identifier = "CampusFencePlugin"
    public let jsName = "CampusFence"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "registerFences", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "unregisterFences", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPendingFixes", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAuthorizationStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestCurrentFix", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestAlwaysUpgrade", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "checkCurrentPresence", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getMonitorState", returnType: CAPPluginReturnPromise)
    ]

    private let defaultsRegionsKey = "campusFence.regions.v1"
    private let defaultsEnabledKey = "campusFence.enabled.v1"
    private let defaultsPendingKey = "campusFence.pendingFixes.v1"

    private let manager = CLLocationManager()
    private var managerReady = false

    /// Fixes that arrived while no JS listener was attached yet
    /// (terminated-app relaunch). Persisted in UserDefaults
    /// (master55), capped at 20, until JS drains them.
    private var pendingFixes: [PluginCallResultData] = []
    private var pendingLoaded = false

    private func loadPendingFixesIfNeeded() {
        if pendingLoaded { return }
        pendingLoaded = true
        pendingFixes = UserDefaults.standard.array(forKey: defaultsPendingKey) as? [PluginCallResultData] ?? []
    }

    private func persistPendingFixes() {
        UserDefaults.standard.set(pendingFixes, forKey: defaultsPendingKey)
    }

    private func bufferFix(_ fix: PluginCallResultData) {
        loadPendingFixesIfNeeded()
        pendingFixes.append(fix)
        if pendingFixes.count > 20 {
            pendingFixes.removeFirst(pendingFixes.count - 20)
        }
        persistPendingFixes()
    }

    /// One-shot fix state (at most one requestLocation in flight).
    private var fixInFlight = false
    private var fixRegionId: String = ""
    /// The JS call waiting on an on-demand one-shot fix
    /// (requestCurrentFix), if any. Resolved by finishFix, rejected
    /// by finishWithoutFix, alongside the fenceEnter delivery.
    private var oneShotCall: CAPPluginCall?
    private var fixTimeoutWork: DispatchWorkItem?
    /// Best (most accurate) fix seen so far for the in-flight one-shot
    /// request (master55). The first fix is often coarse (indoors /
    /// station / Wi-Fi); instead of taking it unconditionally we keep
    /// improving for a few seconds and deliver the best.
    private var bestFix: CLLocation?
    private var bestEffortWork: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// CLMonitor bridge (master56), held as AnyObject because the
    /// bridge class is @available(iOS 17) while the app targets
    /// iOS 15. Nil on iOS < 17 or until fences are first registered.
    private var monitorBridge: AnyObject?
    private let defaultsMonitorSeenKey = "campusFence.monitorSeen.v1"
    /// Last CLMonitor transition per condition (master59), persisted
    /// so getMonitorState can report the satisfied/unsatisfied
    /// distinction to JS even across launches. The master56
    /// watermark-only path dropped that distinction: an exit was
    /// delivered as just another fix and JS could not tell "left at
    /// T" from "arrived at T".
    private let defaultsMonitorLastKey = "campusFence.monitorLast.v1"

    private func recordMonitorEvent(identifier: String, satisfied: Bool, date: Date) {
        var all = UserDefaults.standard.dictionary(forKey: defaultsMonitorLastKey) as? [String: [String: Any]] ?? [:]
        all[identifier] = ["state": satisfied ? "satisfied" : "unsatisfied",
                           "time": date.timeIntervalSince1970 * 1000]
        UserDefaults.standard.set(all, forKey: defaultsMonitorLastKey)
    }

    private func latestMonitorEvent() -> (identifier: String, satisfied: Bool, date: Date)? {
        let all = UserDefaults.standard.dictionary(forKey: defaultsMonitorLastKey) as? [String: [String: Any]] ?? [:]
        var best: (identifier: String, satisfied: Bool, date: Date)?
        for (id, entry) in all {
            guard let state = entry["state"] as? String,
                  let ms = (entry["time"] as? NSNumber)?.doubleValue else { continue }
            let date = Date(timeIntervalSince1970: ms / 1000)
            if best == nil || date > best!.date {
                best = (id, state == "satisfied", date)
            }
        }
        return best
    }
    /// A retrospective fix in flight (reconcileMonitorRecords): when
    /// its one-shot fix lands, finishFix emits it stamped with the
    /// record's transition time and advances the watermark.
    private var retroEventTime: Date?
    private var retroIdentifier: String = ""
    /// Retrospective transitions waiting for their one-shot fix
    /// (from reconcileMonitorRecords and stale CLMonitor stream
    /// events), processed one at a time by pumpRetro().
    private var retroQueue: [(identifier: String, date: Date)] = []

    private func pumpRetro() {
        if fixInFlight || retroEventTime != nil || retroQueue.isEmpty { return }
        let next = retroQueue.removeFirst()
        retroIdentifier = next.identifier
        retroEventTime = next.date
        beginOneShot(regionId: "clmonitor")
    }

    // MARK: - Lifecycle

    @objc public override func load() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.manager.delegate = self
            self.manager.desiredAccuracy = kCLLocationAccuracyBest
            // Deliberately NOT set: allowsBackgroundLocationUpdates — that
            // flag is only for continuous updates, which this plugin never
            // starts. Region monitoring + one-shot fixes do not need it.
            self.managerReady = true
            self.loadPendingFixesIfNeeded()
            self.restoreMonitoringIfNeeded(requestState: true)
        }
    }

    // MARK: - Plugin methods (called from JS)

    @objc func registerFences(_ call: CAPPluginCall) {
        guard let raw = call.getArray("regions"), !raw.isEmpty else {
            return call.reject("registerFences: 'regions' must be a non-empty array")
        }
        var regions: [PluginCallResultData] = []
        for item in raw {
            guard let dict = item as? [String: Any],
                  let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radiusM"] ?? dict["radius"]) else {
                return call.reject("registerFences: each region needs numeric latitude/longitude/radiusM")
            }
            let id = (dict["id"] as? String) ?? "campus"
            regions.append(["id": id, "latitude": lat, "longitude": lon, "radius": radius])
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve() }
            self.ensureManager()
            // Persist so a terminated app can restore monitoring on relaunch.
            UserDefaults.standard.set(regions, forKey: self.defaultsRegionsKey)
            UserDefaults.standard.set(true, forKey: self.defaultsEnabledKey)

            let status = self.manager.authorizationStatus
            if status == .notDetermined {
                // First ask. iOS shows the permission prompt; monitoring is
                // started from locationManagerDidChangeAuthorization once
                // the user decides.
                self.manager.requestAlwaysAuthorization()
            }
            let monitoring = self.startMonitoring(regions: regions)
            self.updateSignificantChangeMonitoring()
            self.ensureMonitorBridge(regions: regions)
            // If we are already inside a fence, that counts as an entry.
            for region in self.monitoredRegions(ours: regions) {
                self.manager.requestState(for: region)
            }
            call.resolve([
                "status": Self.authString(status),
                "monitoring": monitoring
            ])
        }
    }

    @objc func unregisterFences(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve() }
            self.ensureManager()
            let ids = Set(self.persistedRegions().map { $0["id"] as? String ?? "" })
            UserDefaults.standard.set(false, forKey: self.defaultsEnabledKey)
            UserDefaults.standard.removeObject(forKey: self.defaultsRegionsKey)
            for region in self.manager.monitoredRegions where ids.contains(region.identifier) {
                self.manager.stopMonitoring(for: region)
            }
            self.manager.stopMonitoringSignificantLocationChanges()
            if #available(iOS 17.0, *), let bridge = self.monitorBridge as? CampusMonitorBridge {
                self.monitorBridge = nil
                Task { await bridge.stopAll() }
            }
            self.loadPendingFixesIfNeeded()
            self.pendingFixes.removeAll()
            self.persistPendingFixes()
            call.resolve(["status": Self.authString(self.manager.authorizationStatus)])
        }
    }

    @objc func getPendingFixes(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["fixes": []]) }
            self.loadPendingFixesIfNeeded()
            let fixes = self.pendingFixes
            self.pendingFixes.removeAll()
            self.persistPendingFixes()
            call.resolve(["fixes": fixes])
        }
    }

    /// Always-upgrade re-request (master54): JS calls this ONLY after
    /// showing an in-app explanation and the user tapping to proceed
    /// (iOS shows the upgrade prompt once). No-op unless the current
    /// status is authorizedWhenInUse; never fires at launch.
    @objc func requestAlwaysUpgrade(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["status": "unknown", "requested": false]) }
            self.ensureManager()
            let status = self.manager.authorizationStatus
            var requested = false
            if status == .authorizedWhenInUse {
                self.manager.requestAlwaysAuthorization()
                requested = true
            }
            call.resolve(["status": Self.authString(status), "requested": requested])
        }
    }

    /// Launch-time presence fallback (master56): JS calls this once
    /// per launch, after registerFences. For every monitored region
    /// we ask iOS for the CURRENT region state; an `.inside` answer
    /// goes through the normal entry path (one-shot fix -> fenceEnter
    /// event / persisted buffer), so even when the entry event itself
    /// was never delivered (e.g. the app was force-quit and iOS did
    /// not relaunch it), the presence journal still gets honest
    /// evidence stamped with the fix's own time. An "inside now"
    /// answer can only support presence FROM that moment — the JS
    /// journal never backdates it, so a class that already ended
    /// before this launch is not recorded from this evidence alone.
    @objc func checkCurrentPresence(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["status": "unknown", "regions": 0]) }
            self.ensureManager()
            let enabled = UserDefaults.standard.bool(forKey: self.defaultsEnabledKey)
            let regions = self.monitoredRegions(ours: self.persistedRegions())
            if enabled {
                for region in regions {
                    self.manager.requestState(for: region)
                }
            }
            if enabled { self.reconcileMonitorRecords() }
            call.resolve([
                "status": Self.authString(self.manager.authorizationStatus),
                "regions": enabled ? regions.count : 0
            ])
        }
    }

    /// CLMonitor state query (master59): JS calls this once per
    /// launch (reconcileMonitorState) to pick up transitions that
    /// happened while the app was terminated — WITH their
    /// satisfied/unsatisfied distinction, which the JS side needs
    /// to use an exit as "outside at that time" evidence. Waits for
    /// the bridge's record sync (pending transitions are not in
    /// lastEvent until the events stream has been consumed), merges
    /// them into the persisted last-event store, then answers with
    /// the most recent transition across all conditions. Resolves
    /// with time 0 when nothing is known (iOS < 17 included).
    @objc func getMonitorState(_ call: CAPPluginCall) {
        guard #available(iOS 17.0, *), let bridge = monitorBridge as? CampusMonitorBridge else {
            return call.resolve(["time": 0])
        }
        Task {
            let records = await bridge.recordsAfterSync()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return call.resolve(["time": 0]) }
                for record in records {
                    self.recordMonitorEvent(identifier: record.identifier, satisfied: record.satisfied, date: record.date)
                }
                if let latest = self.latestMonitorEvent() {
                    call.resolve([
                        "state": latest.satisfied ? "satisfied" : "unsatisfied",
                        "time": NSNumber(value: Int(latest.date.timeIntervalSince1970 * 1000)),
                        "identifier": latest.identifier
                    ])
                } else {
                    call.resolve(["time": 0])
                }
            }
        }
    }

    @objc func getAuthorizationStatus(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["status": "unknown"]) }
            self.ensureManager()
            call.resolve(["status": Self.authString(self.manager.authorizationStatus)])
        }
    }

    /// On-demand one-shot fix (master38): same requestLocation flow as
    /// a fence entry, but started by JS (map tab open). Rejects with
    /// code "DENIED" when the app has no location permission, "BUSY"
    /// when another on-demand call is already waiting, and
    /// "UNAVAILABLE" when no fix could be obtained.
    @objc func requestCurrentFix(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.reject("plugin unavailable", "UNAVAILABLE") }
            self.ensureManager()
            let status = self.manager.authorizationStatus
            if status == .denied || status == .restricted {
                return call.reject("location permission denied", "DENIED")
            }
            if self.oneShotCall != nil {
                return call.reject("a one-shot fix is already in flight", "BUSY")
            }
            self.oneShotCall = call
            self.beginOneShot(regionId: "manual")
        }
    }

    // MARK: - Region monitoring setup

    private func ensureManager() {
        if !managerReady {
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyBest
            managerReady = true
        }
    }

    private func persistedRegions() -> [PluginCallResultData] {
        return UserDefaults.standard.array(forKey: defaultsRegionsKey) as? [PluginCallResultData] ?? []
    }

    private func restoreMonitoringIfNeeded(requestState: Bool) {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        let regions = persistedRegions()
        guard !regions.isEmpty else { return }
        _ = startMonitoring(regions: regions)
        updateSignificantChangeMonitoring()
        ensureMonitorBridge(regions: regions)
        if requestState {
            for region in monitoredRegions(ours: regions) {
                manager.requestState(for: region)
            }
        }
    }

    /// Starts monitoring the given regions. Returns how many of them are
    /// now monitored. Does nothing when authorization is denied/restricted
    /// (region monitoring cannot work then; JS is told via the status).
    @discardableResult
    private func startMonitoring(regions: [PluginCallResultData]) -> Int {
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return 0 }
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return 0 }
        var count = 0
        for region in monitoredRegions(ours: regions) {
            manager.startMonitoring(for: region)
            count += 1
        }
        return count
    }

    private func monitoredRegions(ours regions: [PluginCallResultData]) -> [CLCircularRegion] {
        var result: [CLCircularRegion] = []
        for dict in regions {
            guard let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radius"] ?? dict["radiusM"]) else { continue }
            var r = radius
            let maxDistance = manager.maximumRegionMonitoringDistance
            if maxDistance > 0 {
                r = min(r, maxDistance)
            }
            r = max(r, 100) // iOS regions below ~100 m are unreliable
            let region = CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                radius: r,
                identifier: (dict["id"] as? String) ?? "campus")
            region.notifyOnEntry = true
            // master55: exits are evidence too — the JS presence
            // journal uses the exit fix (classified with its accuracy)
            // to close the day's presence interval.
            region.notifyOnExit = true
            result.append(region)
        }
        return result
    }

    // MARK: - Significant Location Change (master56)

    /// Last SLC fix actually delivered to JS, for throttling: SLC can
    /// fire in bursts and every delivery lands in the same presence
    /// journal, so near-duplicates add nothing (and must not evict
    /// fence fixes from the capped pending buffer).
    private var lastSLCTime: Date?
    private var lastSLCLocation: CLLocation?

    /// SLC runs alongside region monitoring under the same lifecycle:
    /// started while fences are enabled and the app is authorized,
    /// stopped on unregister / deauthorization. With Always
    /// authorization it can wake (and sometimes relaunch) the app on
    /// a significant move; with WhenInUse it only delivers while the
    /// app runs. It never decides attendance by itself — SLC fixes go
    /// through the same delivery path as fence fixes and the JS side
    /// classifies them with their (usually coarse) accuracy.
    private func updateSignificantChangeMonitoring() {
        let enabled = UserDefaults.standard.bool(forKey: defaultsEnabledKey)
        let status = manager.authorizationStatus
        if enabled && (status == .authorizedAlways || status == .authorizedWhenInUse) {
            manager.startMonitoringSignificantLocationChanges()
        } else {
            manager.stopMonitoringSignificantLocationChanges()
        }
    }

    private func handleSignificantLocation(_ location: CLLocation) {
        if location.horizontalAccuracy < 0 { return }
        if let lastT = lastSLCTime, let lastL = lastSLCLocation,
           Date().timeIntervalSince(lastT) < 300,
           location.distance(from: lastL) < 200 {
            return // near-duplicate of the last delivered SLC fix
        }
        lastSLCTime = Date()
        lastSLCLocation = location
        beginBackgroundTask()
        emitFix([
            "regionId": "slc",
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: Int(location.timestamp.timeIntervalSince1970 * 1000))
        ])
        endBackgroundTask()
    }

    // MARK: - CLMonitor bridge management (master56, iOS 17+)

    private func ensureMonitorBridge(regions: [PluginCallResultData]) {
        guard #available(iOS 17.0, *) else { return }
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        let bridge: CampusMonitorBridge
        if let existing = monitorBridge as? CampusMonitorBridge {
            bridge = existing
        } else {
            bridge = CampusMonitorBridge()
            bridge.onEvent = { [weak self] identifier, satisfied, date in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.recordMonitorEvent(identifier: identifier, satisfied: satisfied, date: date)
                    if Date().timeIntervalSince(date) > 600 {
                        // Delayed delivery of an old transition (the
                        // app was terminated when it happened): an
                        // entry goes through the retrospective path
                        // so the fix is stamped with the transition's
                        // own time. An old exit needs no fix — it is
                        // picked up from the record store by
                        // getMonitorState / reconcileMonitorRecords.
                        if satisfied {
                            if !self.retroQueue.contains(where: { $0.identifier == identifier && $0.date == date }) {
                                self.retroQueue.append((identifier: identifier, date: date))
                            }
                            self.pumpRetro()
                        }
                    } else {
                        // A current transition is the same evidence as
                        // a region transition: one-shot fix, journal
                        // judges it.
                        self.handleEntry(regionId: identifier)
                    }
                }
            }
            monitorBridge = bridge
        }
        let circles = monitoredRegions(ours: regions)
        Task { await bridge.start(name: "mikata-campus-fence", regions: circles) }
    }

    /// Retrospective pickup: compare CLMonitor's persisted records
    /// against the watermark of transitions already delivered. For
    /// the first unseen ENTRY transition, take a one-shot fix;
    /// finishFix emits it stamped with the transition's own time
    /// (regionId "clmonitor") and advances the watermark. If a fix
    /// is already in flight, leave the watermark alone and retry
    /// next launch. Unseen EXIT transitions (master59) take no fix:
    /// their state is stored for getMonitorState (JS uses the exit
    /// as outside evidence with its own timestamp) and the
    /// watermark advances at once.
    private func reconcileMonitorRecords() {
        guard #available(iOS 17.0, *), let bridge = monitorBridge as? CampusMonitorBridge else { return }
        Task {
            let records = await bridge.recordsAfterSync()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                var seen = UserDefaults.standard.dictionary(forKey: self.defaultsMonitorSeenKey) as? [String: Double] ?? [:]
                for record in records {
                    self.recordMonitorEvent(identifier: record.identifier, satisfied: record.satisfied, date: record.date)
                    let ms = record.date.timeIntervalSince1970 * 1000
                    if let prev = seen[record.identifier], prev >= ms { continue }
                    if !record.satisfied {
                        seen[record.identifier] = ms
                        continue
                    }
                    if self.retroIdentifier == record.identifier && self.retroEventTime == record.date { continue }
                    if self.retroQueue.contains(where: { $0.identifier == record.identifier && $0.date == record.date }) { continue }
                    self.retroQueue.append((identifier: record.identifier, date: record.date))
                }
                UserDefaults.standard.set(seen, forKey: self.defaultsMonitorSeenKey)
                self.pumpRetro()
            }
        }
    }

    // MARK: - One-shot fix

    private func handleEntry(regionId: String) {
        beginBackgroundTask()
        beginOneShot(regionId: regionId)
    }

    /// Starts (or joins) the single in-flight one-shot fix. Shared by
    /// fence entries and by requestCurrentFix.
    private func beginOneShot(regionId: String) {
        if fixInFlight {
            // A fix is already on its way; it serves this request too.
            fixRegionId = regionId
            return
        }
        fixInFlight = true
        fixRegionId = regionId
        bestFix = nil
        bestEffortWork?.cancel()
        bestEffortWork = nil
        manager.requestLocation()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.fixInFlight else { return }
            // Prefer the best fix collected while waiting; then the
            // system's cached location if it is fresh and precise
            // enough; otherwise give up silently (unknown = no
            // record, same policy as the web path).
            if let best = self.bestFix {
                self.finishFix(best)
            } else if let cached = self.manager.location,
               cached.horizontalAccuracy >= 0, cached.horizontalAccuracy <= 250,
               Date().timeIntervalSince(cached.timestamp) <= 120 {
                self.finishFix(cached)
            } else {
                self.finishWithoutFix()
            }
        }
        fixTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    /// Delivers a completed fix to JS: live via the fenceEnter event
    /// when a listener is attached, otherwise into the persisted
    /// pending buffer for the next getPendingFixes drain.
    private func emitFix(_ fix: PluginCallResultData) {
        if hasListeners("fenceEnter") {
            notifyListeners("fenceEnter", data: fix)
        } else {
            bufferFix(fix)
        }
    }

    private func finishFix(_ location: CLLocation) {
        fixInFlight = false
        fixTimeoutWork?.cancel()
        fixTimeoutWork = nil
        bestEffortWork?.cancel()
        bestEffortWork = nil
        bestFix = nil
        let isRetro = retroEventTime != nil
        let fix: PluginCallResultData = [
            "regionId": isRetro ? "clmonitor" : fixRegionId,
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: Int((retroEventTime ?? location.timestamp).timeIntervalSince1970 * 1000))
        ]
        emitFix(fix)
        if isRetro {
            // The retrospective evidence is now delivered: advance
            // the watermark for this condition and look for the next
            // unseen transition (one fix per transition).
            var seen = UserDefaults.standard.dictionary(forKey: defaultsMonitorSeenKey) as? [String: Double] ?? [:]
            seen[retroIdentifier] = retroEventTime!.timeIntervalSince1970 * 1000
            UserDefaults.standard.set(seen, forKey: defaultsMonitorSeenKey)
            retroEventTime = nil
            retroIdentifier = ""
            pumpRetro()
            reconcileMonitorRecords()
        }
        if let pending = oneShotCall {
            oneShotCall = nil
            pending.resolve(fix)
        }
        endBackgroundTask()
    }

    private func finishWithoutFix() {
        retroEventTime = nil
        retroIdentifier = ""
        fixInFlight = false
        fixTimeoutWork?.cancel()
        fixTimeoutWork = nil
        bestEffortWork?.cancel()
        bestEffortWork = nil
        bestFix = nil
        if let pending = oneShotCall {
            oneShotCall = nil
            let status = manager.authorizationStatus
            if status == .denied || status == .restricted {
                pending.reject("location permission denied", "DENIED")
            } else {
                pending.reject("no location fix available", "UNAVAILABLE")
            }
        }
        pumpRetro()
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        if backgroundTask != .invalid { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CampusFenceFix") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - CLLocationManagerDelegate

    public func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        handleEntry(regionId: region.identifier)
    }

    public func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        if state == .inside {
            handleEntry(regionId: region.identifier)
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        if !fixInFlight {
            // No one-shot request in flight: this delivery comes from
            // Significant Location Change monitoring (master56).
            handleSignificantLocation(location)
            return
        }
        if location.horizontalAccuracy < 0 { return } // invalid fix; keep waiting for the timeout fallback
        // master55: do not take the first fix unconditionally — it is
        // often coarse. Track the best fix, finish at once when one is
        // precise enough (<= 65 m), otherwise deliver the best seen
        // after ~6 s (the 12 s timeout remains the outer bound).
        if bestFix == nil || location.horizontalAccuracy < bestFix!.horizontalAccuracy {
            bestFix = location
        }
        if location.horizontalAccuracy <= 65 {
            finishFix(location)
            return
        }
        if bestEffortWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.fixInFlight, let best = self.bestFix else { return }
                self.finishFix(best)
            }
            bestEffortWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
        }
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        // Leaving the campus area: take the same one-shot fix. The JS
        // presence journal classifies it (with its accuracy) and, if
        // it is definitely off campus, closes the presence interval.
        handleEntry(regionId: region.identifier)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError {
            switch clError.code {
            case .locationUnknown:
                return // transient; the one-shot request may still deliver
            case .denied:
                notifyListeners("fenceAuth", data: ["status": Self.authString(manager.authorizationStatus)])
                finishWithoutFix()
                return
            default:
                return
            }
        }
    }

    public func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        // A failed region simply never fires. Nothing to record or show;
        // the precise judgement is unaffected.
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        notifyListeners("fenceAuth", data: ["status": Self.authString(status)])
        if status == .authorizedAlways || status == .authorizedWhenInUse {
            // Permission arrived (or was upgraded) after registration:
            // start monitoring the persisted fences now. No requestState
            // here — the JS foreground flow does its own immediate check.
            restoreMonitoringIfNeeded(requestState: false)
        }
        updateSignificantChangeMonitoring()
    }

    // MARK: - Helpers

    private static func authString(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "whenInUse"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return nil
    }
}


// MARK: - CLMonitor bridge (master56, iOS 17+ only)

/// Availability-gated CLMonitor addition. The project targets
/// iOS 15, so this can only ever run alongside the CLCircularRegion
/// monitoring in CampusFencePlugin — never instead of it.
/// CLMonitor's conditions and records persist across launches; at
/// launch the monitor is recreated under the same name, the events
/// stream is consumed (which is also what flushes pending
/// transitions into the records), and record(for:) then exposes
/// each condition's last transition with its own date.
@available(iOS 17.0, *)
final class CampusMonitorBridge {
    struct RecordInfo {
        let identifier: String
        let satisfied: Bool
        let date: Date
    }

    private var monitor: CLMonitor?
    private var eventsTask: Task<Void, Never>?
    /// Called on an arbitrary queue for every state transition
    /// (satisfied = entered, unsatisfied = exited).
    var onEvent: ((String, Bool, Date) -> Void)?

    func start(name: String, regions: [CLCircularRegion]) async {
        if monitor == nil {
            monitor = await CLMonitor(name)
        }
        guard let monitor = monitor else { return }
        for region in regions {
            let condition = CLMonitor.CircularGeographicCondition(
                center: region.center, radius: region.radius)
            await monitor.add(condition, identifier: region.identifier)
        }
        if eventsTask == nil {
            eventsTask = Task { [weak self] in
                guard let self = self, let monitor = self.monitor else { return }
                do {
                    for try await event in await monitor.events {
                        let satisfied: Bool
                        switch event.state {
                        case .satisfied: satisfied = true
                        case .unsatisfied: satisfied = false
                        default: continue
                        }
                        self.onEvent?(event.identifier, satisfied, event.date)
                    }
                } catch {
                    // Stream ended (monitor recreated elsewhere);
                    // records remain readable via recordsAfterSync.
                }
            }
        }
    }

    /// Waits briefly so pending transitions are flushed into the
    /// records (unprocessed changes are NOT reflected in lastEvent),
    /// then returns every condition's last transition (state changes
    /// only; .unknown states are dropped).
    func recordsAfterSync() async -> [RecordInfo] {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let monitor = monitor else { return [] }
        var out: [RecordInfo] = []
        for id in await monitor.identifiers {
            if let record = await monitor.record(for: id) {
                switch record.lastEvent.state {
                case .satisfied:
                    out.append(RecordInfo(identifier: id, satisfied: true, date: record.lastEvent.date))
                case .unsatisfied:
                    out.append(RecordInfo(identifier: id, satisfied: false, date: record.lastEvent.date))
                default:
                    continue
                }
            }
        }
        return out
    }

    func stopAll() async {
        eventsTask?.cancel()
        eventsTask = nil
        guard let monitor = monitor else { return }
        for id in await monitor.identifiers {
            await monitor.remove(id)
        }
    }
}
