import Capacitor
import CoreLocation
import Foundation
import UIKit
import WebKit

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
///   UserDefaults (master55; capped at 200 since master63, raised to 500 in master64 so a
///   long terminated stretch cannot evict unjudged fixes oldest-first) so an entry taken while the
///   app was terminated is not lost; they are never sent anywhere and
///   are cleared as soon as JS drains them.
/// - `startUpdatingLocation` is never called anywhere in this plugin.
/// - master78 (2026-12-21): on the first launch after the app
///   version/build changes, ONLY the WKWebView HTTP caches (disk +
///   memory) are removed from the default website data store, so a
///   new build can never be served the previous build's cached web
///   files (Komazawa master58 pattern). Local storage, IndexedDB,
///   cookies and every other data type are left untouched, so app
///   data and the Firebase Auth session survive.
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
/// master61 (2026-12-14, crash alignment): the native machinery is
/// aligned to Sophia's round 57/58 implementation, which is stable on
/// the user's device, after the master56–59 native additions were
/// followed by real-device crashes. Aligned areas:
/// - CLMonitor: Sophia's CampusMonitorHelper shape — ONE condition
///   (the campus-center fence), the monitor is created once and
///   reused, the events stream has exactly one consumer, events are
///   delivered on the main queue, and ALL CLMonitor API interaction
///   lives inside the @available helper class (the plugin class never
///   names the CLMonitor type and never awaits). Aoyama's
///   CampusMonitorBridge (all-fences conditions, a fresh Task per
///   start call racing on the monitor property, recordsAfterSync's
///   1.5 s sleep, the retro one-shot queue and the recursive
///   reconcile in finishFix) is removed.
/// - SLC: Sophia's gating — started only under authorizedAlways (it
///   cannot relaunch a terminated app under WhenInUse), restored from
///   a persisted flag, stale fixes (>10 min) rejected, deliveries
///   deduped against the newest stored fix. Aoyama previously started
///   SLC under WhenInUse too and throttled only in memory.
/// - One-shot: Sophia's shape — a coarse fix is held and delivered
///   after 4 s if nothing better arrives; the best-fix improvement
///   loop (master55) is removed.
/// - Exits: Sophia's shape — a region exit / outside determination
///   persists the exit as evidence (into the monitorLast store the JS
///   reconcile reads) instead of taking another one-shot fix.
/// Aoyama's JS-facing contract is unchanged: same plugin methods,
/// `requestCurrentFix` still rejects with DENIED / BUSY /
/// UNAVAILABLE, `checkCurrentPresence` still re-asks requestState at
/// launch, and all pre-master61 UserDefaults keys keep their values.
///
/// master62 (2026-12-14, launch-crash narrowing): master61's build
/// still crashed on the user's device at launch, immediately after
/// the splash illustration. The launch-crash audit's top suspects
/// (background-wake watchdog load, CLMonitor bridge races, stale
/// persisted-state handling) all root in the CLMonitor state the
/// master56–61 builds persisted on device, so master62 changes
/// exactly two things and nothing else:
/// - The helper's CLMonitor gets a FRESH name
///   ("aoyamaCampusFenceMonitor", Sophia's naming convention). The
///   pre-master62 monitor and its four persisted conditions are
///   never opened again — there are no condition-removal calls
///   anywhere; the old state is simply abandoned in place.
/// - Monitor creation is single-flight: one in-flight creation Task
///   that every caller awaits, and fetchLastState never creates a
///   monitor (it answers "unknown" when start() has not run, and
///   awaits start()'s in-flight creation otherwise). The first
///   record the fresh monitor ever reports only establishes the
///   reconcile baseline (see fetchLastState), so the switch itself
///   cannot produce a phantom entry/exit judgement.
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
    /// New in master61 (Sophia's key names): persisted "was running"
    /// flags so SLC / CLMonitor restore after a relaunch exactly when
    /// they were running before the process died.
    private let defaultsSLCKey = "campusFence.slc.v1"
    private let defaultsMonitorKey = "campusFence.clmonitor.v1"
    /// master78: last launched app "short (build)" string — the gate
    /// for the one-time WKWebView HTTP-cache clear on build change.
    private let defaultsLaunchedBuildKey = "mikata.launchedBuild.v1"

    private let manager = CLLocationManager()
    private var managerReady = false

    /// Fixes that arrived while no JS listener was attached yet
    /// (terminated-app relaunch). Persisted in UserDefaults
    /// (master55), capped at 200 (master63) -> 500 (master64: unjudged
    /// evidence must not be evicted while the app stays terminated),
    /// until JS drains them.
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
        if pendingFixes.count > 500 {
            pendingFixes.removeFirst(pendingFixes.count - 500)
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
    /// Best coarse fix (>250 m) seen while waiting for a precise one
    /// (Sophia shape). Delivered for map display / journal evidence if
    /// nothing better arrives within a few seconds; the JS side gates
    /// attendance on accuracy either way.
    private var pendingCoarseFix: CLLocation?
    private var coarseWork: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// True while Significant Location Change monitoring is running
    /// in this process (Sophia shape). The persisted flag
    /// (defaultsSLCKey) records that it should be restored on relaunch.
    private var slcActive = false
    /// Timestamp (ms) of the newest fix delivered or buffered, for
    /// SLC dedupe (Sophia dedupes against the newest stored fix).
    private var lastFixTimeMs: Double = 0

    /// CLMonitor (iOS 17+) helper holder (Sophia shape). Stored as
    /// Any because the helper type does not exist on the iOS 15
    /// deployment target; every access is inside an @available
    /// helper method below. ALL CLMonitor API interaction lives
    /// inside CampusMonitorHelper (end of this file) — the plugin
    /// class itself never names the CLMonitor type, never awaits,
    /// and never calls an @available method from inside a closure.
    private var monitorHelperHolder: Any?
    private var monitorActive = false
    /// The CLMonitor identity (master62): a fresh name that has
    /// never existed on any device. The pre-master62 monitor (whose
    /// four persisted conditions the master56–61 builds registered)
    /// is never opened again; its state stays abandoned on device.
    private let monitorName = "aoyamaCampusFenceMonitor"
    private let monitorConditionId = "campus-center"

    /// Last known transition per identifier (master59), persisted so
    /// getMonitorState can report the satisfied/unsatisfied
    /// distinction to JS even across launches. CLMonitor stream
    /// events and region exits both record here; it is the evidence
    /// channel the JS reconcile (noteMonitorEvent) consumes.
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

    // MARK: - Lifecycle

    @objc public override func load() {
        clearWebHTTPCacheIfBuildChanged()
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

    /// master78 (2026-12-21): on the first launch after the app
    /// version/build changes, remove ONLY the WKWebView HTTP caches
    /// (disk + memory) from the default website data store, so the
    /// new build can never be served the previous build's cached
    /// web files. The removal set contains exactly those two cache
    /// types and nothing else: local storage, session storage,
    /// IndexedDB, cookies and all other website data types are
    /// left untouched, so app data and the Firebase Auth session
    /// (IndexedDB-backed web persistence) survive. Gated by a
    /// UserDefaults record of the last launched "short (build)"
    /// string; launches of the same build do nothing.
    private func clearWebHTTPCacheIfBuildChanged() {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? ""
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        let current = short + " (" + build + ")"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: defaultsLaunchedBuildKey) == current { return }
        defaults.set(current, forKey: defaultsLaunchedBuildKey)
        let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(
            ofTypes: cacheTypes,
            modifiedSince: Date(timeIntervalSince1970: 0)) { }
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
            self.startSLCIfAppropriate()
            self.startMonitorIfAppropriate()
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
            // master86: OFF (unregister) must NOT discard unprocessed
            // evidence. The pending-fix buffer (campusFence.pendingFixes.v1)
            // is the only store of fence/SLC events the JS side has not
            // drained yet; wiping it here destroyed attendance evidence
            // for classes whose judgement had not run. Monitoring stops
            // (fences above, SLC/CLMonitor below), but buffered evidence
            // is retained and drains on the next launch / re-register.
            self.stopSLC()
            self.stopMonitor()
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
    /// (master61: the CLMonitor record sync that used to ride along
    /// here moved into getMonitorState, Sophia-style; this method is
    /// back to requestState only.)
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
            call.resolve([
                "status": Self.authString(self.manager.authorizationStatus),
                "regions": enabled ? regions.count : 0
            ])
        }
    }

    /// CLMonitor state query (master59; master61 Sophia shape): JS
    /// calls this once per launch (reconcileMonitorState) to pick up
    /// transitions that happened while the app was terminated — WITH
    /// their satisfied/unsatisfied distinction, which the JS side
    /// needs to use an exit as "outside at that time" evidence.
    /// Answers with the most recent transition known: the CLMonitor
    /// record's lastEvent (via the helper's fetchLastState) merged
    /// with the persisted last-event store (which the events stream
    /// and region exits record into). Resolves with time 0 when
    /// nothing is known (iOS < 17 included).
    @objc func getMonitorState(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["time": 0]) }
            self.ensureManager()
            if #available(iOS 17.0, *) {
                self.startMonitorIfAppropriate()
                guard UserDefaults.standard.bool(forKey: self.defaultsEnabledKey),
                      self.manager.authorizationStatus == .authorizedAlways else {
                    return self.resolveMonitorState(call, recordState: nil, recordTimeMs: 0)
                }
                let g = self.monitorGeometry()
                self.monitorHelper().fetchLastState(latitude: g.lat, longitude: g.lon, radius: g.radius) { [weak self] state, timeMs in
                    // Delivered on the main queue by the helper.
                    guard let self = self else { return call.resolve(["time": 0]) }
                    self.resolveMonitorState(call, recordState: state, recordTimeMs: timeMs)
                }
            } else {
                self.resolveMonitorState(call, recordState: nil, recordTimeMs: 0)
            }
        }
    }

    /// Merges a CLMonitor record reading (state + timeMs, if any)
    /// with the persisted last-event store and resolves the call
    /// with whichever transition is newest. Main queue only.
    private func resolveMonitorState(_ call: CAPPluginCall, recordState: String?, recordTimeMs: Int) {
        var best: (identifier: String, satisfied: Bool, date: Date)?
        if let latest = latestMonitorEvent() {
            best = latest
        }
        if let recordState = recordState, recordTimeMs > 0,
           recordState == "satisfied" || recordState == "unsatisfied" {
            let date = Date(timeIntervalSince1970: Double(recordTimeMs) / 1000)
            if best == nil || date > best!.date {
                best = (monitorConditionId, recordState == "satisfied", date)
            }
        }
        if let best = best {
            call.resolve([
                "state": best.satisfied ? "satisfied" : "unsatisfied",
                "time": NSNumber(value: Int(best.date.timeIntervalSince1970 * 1000)),
                "identifier": best.identifier
            ])
        } else {
            call.resolve(["time": 0])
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
            self.handleEntry(regionId: "manual")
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
        // SLC / CLMonitor were running before this process died:
        // restore them too (Sophia shape, persisted flags).
        if UserDefaults.standard.bool(forKey: defaultsSLCKey) {
            startSLCIfAppropriate()
        }
        if UserDefaults.standard.bool(forKey: defaultsMonitorKey) {
            startMonitorIfAppropriate()
        }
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
            // Exits are evidence too: the exit is persisted (see
            // didExitRegion) so the JS presence journal can close the
            // day's presence interval at the real departure time.
            region.notifyOnExit = true
            result.append(region)
        }
        return result
    }

    // MARK: - Significant Location Change (Sophia shape)

    /// Starts SLC monitoring when attendance is enabled and the app
    /// holds authorizedAlways. Under WhenInUse SLC is deliberately NOT
    /// started: it cannot relaunch a terminated app in that state, so
    /// it would add nothing over the fences; it starts automatically
    /// from locationManagerDidChangeAuthorization if the user upgrades
    /// to Always later. (Aoyama master56–60 started it under WhenInUse
    /// too; aligned to Sophia in master61.)
    private func startSLCIfAppropriate() {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        guard CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        if !slcActive {
            manager.startMonitoringSignificantLocationChanges()
            slcActive = true
        }
        UserDefaults.standard.set(true, forKey: defaultsSLCKey)
    }

    private func stopSLC() {
        if slcActive {
            manager.stopMonitoringSignificantLocationChanges()
            slcActive = false
        }
        UserDefaults.standard.set(false, forKey: defaultsSLCKey)
    }

    /// Handles a location delivered by SLC (i.e. NOT by the one-shot
    /// requestLocation machinery). Same delivery contract as a fence
    /// fix (fenceEnter event / persisted pending buffer). Dedupes
    /// against the newest stored fix: a fence entry and an SLC
    /// delivery for the same arrival typically land seconds apart,
    /// and one stored fix is enough for the JS journal.
    private func handleSLCLocation(_ location: CLLocation) {
        if location.horizontalAccuracy < 0 { return }
        // SLC can hand back a stale cached location on start; a fix
        // older than 10 minutes says nothing about being here now.
        if Date().timeIntervalSince(location.timestamp) > 600 { return }
        let tsMs = Double(Int(location.timestamp.timeIntervalSince1970 * 1000))
        if lastFixTimeMs > 0, abs(tsMs - lastFixTimeMs) <= 120000 {
            return // a fence fix for this arrival is already stored
        }
        emitFix([
            "regionId": "slc",
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: Int(location.timestamp.timeIntervalSince1970 * 1000))
        ])
    }

    // MARK: - CLMonitor (iOS 17+; Sophia shape, isolated in helper)
    //
    // All CLMonitor API use lives in CampusMonitorHelper (end of
    // file). The methods below are the plugin-side glue only: runtime
    // guards, plain-value hand-off, and CAPPluginCall resolution. No
    // CLMonitor type is named here, no @available method is called
    // from a closure, and nothing in this class awaits.

    /// The campus-center condition's geometry as plain values, from
    /// the persisted fences (id "campus-center"), falling back to
    /// the first fence and then to the Aoyama campus centre.
    private func monitorGeometry() -> (lat: Double, lon: Double, radius: Double) {
        let regions = persistedRegions()
        let center = regions.first(where: { ($0["id"] as? String) == monitorConditionId }) ?? regions.first
        let lat = center.flatMap { Self.doubleValue($0["latitude"] ?? $0["lat"]) } ?? 35.6611
        let lon = center.flatMap { Self.doubleValue($0["longitude"] ?? $0["lon"]) } ?? 139.7106
        let radius = center.flatMap { Self.doubleValue($0["radiusM"] ?? $0["radius"]) } ?? 390
        return (lat, lon, radius)
    }

    @available(iOS 17.0, *)
    private func monitorHelper() -> CampusMonitorHelper {
        if let existing = monitorHelperHolder as? CampusMonitorHelper {
            return existing
        }
        let helper = CampusMonitorHelper(name: monitorName, conditionId: monitorConditionId)
        helper.onEvent = { [weak self] kind, timeMs in
            // Delivered on the main queue by the helper.
            guard let self = self else { return }
            let date = Date(timeIntervalSince1970: Double(timeMs) / 1000)
            if kind == "entry" {
                // Record with the EVENT's date first: even if the
                // fix below never lands, the entry fact and its true
                // time survive for the JS reconcile.
                self.recordMonitorEvent(identifier: self.monitorConditionId, satisfied: true, date: date)
                self.handleEntry(regionId: self.monitorConditionId)
            } else if kind == "exit" {
                self.recordMonitorEvent(identifier: self.monitorConditionId, satisfied: false, date: date)
            }
        }
        monitorHelperHolder = helper
        return helper
    }

    /// Starts CLMonitor alongside the fences when attendance is
    /// enabled and the app holds authorizedAlways (background
    /// relaunch and record keeping need Always; under WhenInUse the
    /// fences + requestState fallback already cover the launch
    /// path). Sophia shape; Aoyama master56–60 also started it under
    /// WhenInUse.
    private func startMonitorIfAppropriate() {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        guard !monitorActive else { return }
        if #available(iOS 17.0, *) {
            monitorActive = true
            UserDefaults.standard.set(true, forKey: defaultsMonitorKey)
            let g = monitorGeometry()
            monitorHelper().start(latitude: g.lat, longitude: g.lon, radius: g.radius)
        }
    }

    private func stopMonitor() {
        UserDefaults.standard.set(false, forKey: defaultsMonitorKey)
        monitorActive = false
        if #available(iOS 17.0, *) {
            if let helper = monitorHelperHolder as? CampusMonitorHelper {
                helper.stop()
            }
        }
        monitorHelperHolder = nil
    }

    // MARK: - One-shot fix

    private func handleEntry(regionId: String) {
        beginBackgroundTask()
        if fixInFlight {
            // A fix is already on its way; it serves this entry too.
            fixRegionId = regionId
            return
        }
        fixInFlight = true
        fixRegionId = regionId
        manager.requestLocation()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.fixInFlight else { return }
            // Fall back to the best coarse fix seen, then the system's
            // cached location if it is fresh. Coarse fixes are
            // delivered for map display / journal evidence (JS gates
            // attendance on accuracy); discarding them left the map
            // at "not obtained" forever when only approximate
            // location was granted.
            if let coarse = self.pendingCoarseFix {
                self.finishFix(coarse)
            } else if let cached = self.manager.location,
               cached.horizontalAccuracy >= 0,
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
        if let t = fix["time"] as? NSNumber {
            lastFixTimeMs = t.doubleValue
        }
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
        coarseWork?.cancel()
        coarseWork = nil
        pendingCoarseFix = nil
        let fix: PluginCallResultData = [
            "regionId": fixRegionId,
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: Int(location.timestamp.timeIntervalSince1970 * 1000))
        ]
        emitFix(fix)
        if let pending = oneShotCall {
            oneShotCall = nil
            pending.resolve(fix)
        }
        endBackgroundTask()
    }

    private func finishWithoutFix() {
        fixInFlight = false
        fixTimeoutWork?.cancel()
        fixTimeoutWork = nil
        coarseWork?.cancel()
        coarseWork = nil
        pendingCoarseFix = nil
        if let pending = oneShotCall {
            oneShotCall = nil
            let status = manager.authorizationStatus
            if status == .denied || status == .restricted {
                pending.reject("location permission denied", "DENIED")
            } else {
                pending.reject("no location fix available", "UNAVAILABLE")
            }
        }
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
        } else if state == .outside {
            // A launch-time outside determination closes any stay
            // interval whose real exit was missed (e.g. the app was
            // terminated). Recorded as exit evidence in the same
            // store getMonitorState reads; JS only uses it when an
            // interval is actually open, so a plain off-campus launch
            // is harmless. Only record when the newest stored record
            // for this region is not already an exit, so ordinary
            // off-campus launches do not churn the store.
            recordExitEvidence(regionId: region.identifier)
        }
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        // Persist the exit so the stay interval closes at the real
        // departure time, even if the app was relaunched in the
        // background just for this event and dies again right after.
        // (Sophia shape; master56–60 took another one-shot fix here,
        // adding a full wake + fix cycle to every exit.)
        recordExitEvidence(regionId: region.identifier)
    }

    /// Records an exit transition for a region into the monitorLast
    /// store, unless that region's newest stored record is already
    /// an exit (Sophia's flood guard, adapted to this store).
    private func recordExitEvidence(regionId: String) {
        let all = UserDefaults.standard.dictionary(forKey: defaultsMonitorLastKey) as? [String: [String: Any]] ?? [:]
        if let entry = all[regionId], (entry["state"] as? String) == "unsatisfied" {
            return
        }
        recordMonitorEvent(identifier: regionId, satisfied: false, date: Date())
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        if !fixInFlight {
            // No one-shot request is running, so this delivery came
            // from Significant Location Change monitoring.
            if slcActive { handleSLCLocation(location) }
            return
        }
        if location.horizontalAccuracy < 0 { return } // invalid fix; keep waiting for the timeout fallback
        if location.horizontalAccuracy > 250 {
            // Coarse fix (approximate location / indoors): keep
            // waiting briefly for a precise one, but do not discard
            // it — deliver it if nothing better arrives within 4 s.
            if pendingCoarseFix == nil || location.horizontalAccuracy < (pendingCoarseFix?.horizontalAccuracy ?? .greatestFiniteMagnitude) {
                pendingCoarseFix = location
            }
            if coarseWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, self.fixInFlight, let coarse = self.pendingCoarseFix else { return }
                    self.finishFix(coarse)
                }
                coarseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
            }
            return
        }
        finishFix(location)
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
            // An upgrade to Always also unlocks SLC wake-ups and
            // CLMonitor (Sophia shape).
            if status == .authorizedAlways {
                startSLCIfAppropriate()
                startMonitorIfAppropriate()
            }
        } else if status == .denied || status == .restricted {
            // SLC cannot work without permission; stop it cleanly.
            if slcActive {
                manager.stopMonitoringSignificantLocationChanges()
                slcActive = false
            }
        }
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

// MARK: - CLMonitor helper (iOS 17+)

/// Owns every CLMonitor interaction for CampusFencePlugin.
///
/// Sophia round 56 isolation, adopted verbatim in shape: the whole
/// surface is one @available class — the monitor is a stored
/// property (no Any boxing, no casts), async work starts in plain
/// internal Tasks, and the plugin only ever sees plain values
/// (latitude/longitude/radius in, kind+timeMs / state+timeMs out,
/// always delivered on the main queue). Aoyama's master56
/// CampusMonitorBridge instead let several plugin-spawned Tasks race
/// on an optional monitor property and re-added every fence as a
/// condition on every start; this helper monitors the single
/// campus-center condition and `start` is a no-op once the events
/// consumer exists.
@available(iOS 17.0, *)
final class CampusMonitorHelper {
    /// Called on the main queue for each monitor event: kind is
    /// "entry" (condition satisfied) or "exit" (unsatisfied), timeMs
    /// is the EVENT's own date (the actual transition time).
    var onEvent: ((String, Int) -> Void)?

    private let name: String
    private let conditionId: String
    private var monitor: CLMonitor?
    /// The single in-flight monitor creation (master62). Every
    /// caller that needs the monitor awaits this one Task, so
    /// concurrent start() / fetchLastState() calls can never create
    /// two CLMonitor instances racing on the `monitor` property.
    private var creationTask: Task<CLMonitor, Never>?
    private var eventsTask: Task<Void, Never>?
    /// CLServiceSession (iOS 18+), boxed as Any so this iOS 17 class
    /// needs no iOS 18-annotated stored property.
    private var sessionHolder: Any?

    init(name: String, conditionId: String) {
        self.name = name
        self.conditionId = conditionId
    }

    /// Creates the monitor (once), registers the condition if
    /// needed, and starts consuming the events stream. Safe to call
    /// repeatedly. The aligned shape monitors the campus-center
    /// condition only.
    func start(latitude: Double, longitude: Double, radius: Double) {
        if eventsTask != nil { return }
        eventsTask = Task { [weak self] in
            guard let self = self else { return }
            let monitor = await self.ensureMonitor(latitude: latitude, longitude: longitude, radius: radius)
            // CLMonitor.Events is a THROWING async sequence: iterating
            // it requires `try`, and the thrown error must be handled.
            // On error the stream is dead; clear eventsTask so a later
            // start() can subscribe again.
            do {
                for try await event in await monitor.events {
                    if event.identifier != self.conditionId { continue }
                    let kind: String
                    switch event.state {
                    case .satisfied: kind = "entry"
                    case .unsatisfied: kind = "exit"
                    default: continue
                    }
                    let timeMs = Int(event.date.timeIntervalSince1970 * 1000)
                    let handler = self.onEvent
                    DispatchQueue.main.async {
                        handler?(kind, timeMs)
                    }
                }
            } catch {
                self.eventsTask = nil
            }
        }
    }

    /// Stops consuming events. The condition is deliberately left
    /// registered (master62: no condition-removal calls anywhere);
    /// a stopped helper just drops its references, and a later
    /// start() re-creates the monitor object and re-subscribes.
    func stop() {
        eventsTask?.cancel()
        eventsTask = nil
        monitor = nil
        creationTask = nil
        sessionHolder = nil
    }

    /// UserDefaults key for the reconcile baseline of the master62
    /// monitor: the first (name|state|timeMs) record ever read from
    /// it. That first record is the monitor's initial state
    /// evaluation, not a transition, so it is never reported.
    private static let baselineDefaultsKey = "campusFence.clmonitorBaseline.v1"

    /// Reads the condition's record and reports its lastEvent as
    /// (state, timeMs) on the main queue; ("unknown", 0) when there
    /// is no record yet.
    ///
    /// master62: this NEVER creates a monitor. start() is the only
    /// creator — when a creation is already in flight (the plugin's
    /// getMonitorState runs startMonitorIfAppropriate first) this
    /// awaits that one Task and reads its monitor; when no monitor
    /// exists and none is being created, the answer is "unknown".
    /// Also, the first record ever read from the fresh master62
    /// monitor only establishes the baseline (see baselineDefaultsKey)
    /// and is reported as "unknown": it is the initial state
    /// evaluation produced by the name switch itself, not an entry
    /// or exit the user made, so it must never be judged.
    func fetchLastState(latitude: Double, longitude: Double, radius: Double,
                        completion: @escaping (String, Int) -> Void) {
        Task { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion("unknown", 0) }
                return
            }
            let monitor: CLMonitor
            if let existing = self.monitor {
                monitor = existing
            } else if let inFlight = self.creationTask {
                monitor = await inFlight.value
                if self.monitor == nil { self.monitor = monitor }
            } else {
                DispatchQueue.main.async { completion("unknown", 0) }
                return
            }
            var state = "unknown"
            var timeMs = 0
            if let record = await monitor.record(for: self.conditionId) {
                let ev = record.lastEvent
                switch ev.state {
                case .satisfied: state = "satisfied"
                case .unsatisfied: state = "unsatisfied"
                default: state = "unknown"
                }
                timeMs = Int(ev.date.timeIntervalSince1970 * 1000)
                if state != "unknown" {
                    // Baseline guard (master62): the first record
                    // read from this monitor is stored and answered
                    // as "unknown"; the same record read again on a
                    // later launch stays "unknown". Only a record
                    // that CHANGES afterwards is a real transition.
                    let pair = "\(self.name)|\(state)|\(timeMs)"
                    let defaults = UserDefaults.standard
                    if let baseline = defaults.string(forKey: Self.baselineDefaultsKey) {
                        if baseline == pair {
                            state = "unknown"
                            timeMs = 0
                        }
                    } else {
                        defaults.set(pair, forKey: Self.baselineDefaultsKey)
                        state = "unknown"
                        timeMs = 0
                    }
                }
            }
            DispatchQueue.main.async {
                completion(state, timeMs)
            }
        }
    }

    /// Returns the process's single monitor. Creation is
    /// single-flight (master62): the first caller stores ONE
    /// creation Task — synchronously, before any await — and every
    /// concurrent caller awaits that same Task, so exactly one
    /// CLMonitor instance is ever created per process. The creator
    /// also registers the campus-center condition (and, on iOS 18+,
    /// an Always service session) before the Task completes.
    private func ensureMonitor(latitude: Double, longitude: Double, radius: Double) async -> CLMonitor {
        if let existing = monitor { return existing }
        if let inFlight = creationTask {
            let created = await inFlight.value
            if monitor == nil { monitor = created }
            return created
        }
        if #available(iOS 18.0, *) {
            // Background event delivery on iOS 18+ expects the app to
            // hold a service session for Always access.
            if sessionHolder == nil {
                sessionHolder = CLServiceSession(authorization: .always)
            }
        }
        let name = self.name
        let conditionId = self.conditionId
        let task = Task { () -> CLMonitor in
            let created = await CLMonitor(name)
            let ids = await created.identifiers
            if !ids.contains(conditionId) {
                let condition = CLMonitor.CircularGeographicCondition(
                    center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                    radius: radius)
                await created.add(condition, identifier: conditionId)
            }
            return created
        }
        creationTask = task
        let created = await task.value
        monitor = created
        creationTask = nil
        return created
    }
}
