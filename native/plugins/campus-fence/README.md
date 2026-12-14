# mikata-campus-fence (local Capacitor plugin, iOS only)

Purpose: wake the app when the device enters the campus area so the
auto-attendance check can run in the background — **without** continuous
location tracking (the previous `@capacitor-community/background-geolocation`
watcher kept iOS's location arrow permanently lit in the Dynamic Island).

How it works:

- JS calls `CampusFence.registerFences({ regions: [{id, latitude, longitude, radiusM}] })`
  with the 3 fence circles defined as `CAMPUS_FENCES` in `index.html`.
- The plugin registers them as `CLCircularRegion`s (iOS region monitoring).
  iOS itself watches the fences; no location updates run in the background.
- On entry, iOS wakes the app (or relaunches it if terminated — the region
  definitions and the enabled flag are persisted in UserDefaults and
  monitoring is restored in the plugin's `load()`). The plugin then takes
  ONE one-shot fix (`requestLocation()`) and emits a `fenceEnter` event:
  `{ regionId, latitude, longitude, accuracy, time }`.
- If no JS listener was attached yet (terminated relaunch), the fix is
  buffered in UserDefaults (max 20, master55) and the JS side drains it with
  `getPendingFixes()` right after its boot-time registration. Fence
  exits take the same one-shot fix (departure evidence for the JS
  presence journal). master56 adds: Significant Location Change
  monitoring alongside the fences, a `checkCurrentPresence` launch
  fallback (requestState), and — on iOS 17+ only, alongside (never
  instead of) region monitoring — a CLMonitor bridge whose persisted
  records are compared against a watermark at launch so missed
  transitions are delivered stamped with their own time.
- `unregisterFences()` stops monitoring and clears the persisted state;
  it is called when the user turns the in-app location setting OFF.
- Authorization changes are reported as `fenceAuth` events
  (`{ status: "always" | "whenInUse" | "denied" | "restricted" | "notDetermined" }`).
  Region delivery in the background requires "Always"; with "While Using"
  the fences stay inactive in the background and the settings UI says so.

The fence is only a wake-up trigger. Attendance is decided by the existing
precise JS judgement (`geoOnCampusAt`: centre circle ∪ per-building
circles) applied to the one-shot fix — never by the fence itself.

Android is not implemented by this plugin: on Android the app keeps using
`@capacitor-community/background-geolocation` exactly as before (the JS
bridge picks the implementation per platform).
