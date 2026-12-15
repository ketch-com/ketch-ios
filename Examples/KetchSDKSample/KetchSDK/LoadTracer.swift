//
//  LoadTracer.swift
//  KetchSDK
//
//  Records one timeline per SDK load: native marks, KetchEventListener callbacks, and what
//  happens inside the SDK's WebView (network requests, document lifecycle, experience render
//  and first paint). Every entry is stamped in Unix epoch milliseconds, which WebKit's
//  `performance.timeOrigin + performance.now()` shares with `Date()`, so native and WebView
//  entries sit on one clock. Offsets are reported relative to t0 (the SDK create/reload call).
//
//  Output: live `[KetchPerf]` console lines, a sorted summary once the experience has painted,
//  and a JSON file per run in the app's Documents/ketch-perf folder.
//

import Foundation
import UIKit
import WebKit

/// Launch arguments that make each launch a repeatable load, e.g.
/// `-KetchPerfCache cold -KetchPerfFreshIdentity YES -KetchPerfLabel baseline`.
enum PerfOptions {
    enum CacheMode: String {
        /// Remove all WebKit data, HTTP cache included, before the SDK starts.
        case cold
        /// Remove WebKit data except the HTTP cache: consent state (cookies, localStorage,
        /// IndexedDB) is gone, but cached boot.js / ketch-sdk.js / config.json / ip are served
        /// from disk while their Cache-Control max-age keeps them fresh.
        case warm
    }

    /// `-KetchPerfCache cold|warm`; nil leaves WebKit data as the last launch left it.
    static var cache: CacheMode? { UserDefaults.standard.string(forKey: "KetchPerfCache").flatMap(CacheMode.init) }

    /// Cache mode for a load started from inside the app: the launch mode, else cold.
    static var rerunCache: CacheMode { cache ?? .cold }

    /// One line for the on-screen timeline saying what the cache held when the run started.
    static func cacheDescription(_ mode: CacheMode?) -> String {
        switch mode {
        case .cold: return "No caching."
        case .warm: return "Warm cache: cacheable files served from disk."
        case nil: return "Cache not cleared: files may come from disk."
        }
    }

    static var websiteDataTypesToRemove: Set<String> { websiteDataTypes(toRemoveFor: cache) }

    static func websiteDataTypes(toRemoveFor mode: CacheMode?) -> Set<String> {
        let all = WKWebsiteDataStore.allWebsiteDataTypes()
        switch mode {
        case .cold: return all
        case .warm: return all.subtracting([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache])
        case nil: return []
        }
    }

    /// The device the app runs on; in the simulator, the simulated device's name.
    static var deviceDescription: String {
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.name
        return "\(name), iOS \(UIDevice.current.systemVersion)"
    }
    /// Replace every configured identity value with a new UUID so the server has no stored consent.
    static var freshIdentity: Bool { UserDefaults.standard.bool(forKey: "KetchPerfFreshIdentity") }
    /// Free-text label written into the summary and the JSON file.
    static var label: String { UserDefaults.standard.string(forKey: "KetchPerfLabel") ?? "" }
}

final class LoadTracer: NSObject, ObservableObject {
    static let shared = LoadTracer()

    struct Entry: Codable, Identifiable {
        var id = UUID()
        /// Start, epoch ms.
        let t: Double
        /// End, epoch ms, for spans (network requests).
        var end: Double?
        /// app (native code in the sample app) | event (KetchEventListener callback) |
        /// webview (inside the SDK's WebView) | network (request made by the WebView)
        let source: String
        let name: String
        var detail: String?
    }

    struct Milestone: Identifiable {
        var id: String { name }
        let name: String
        let offset: Double?
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var milestones: [Milestone] = []
    @Published private(set) var runNumber = 0
    /// Cache mode and network profile the current run started with.
    @Published private(set) var runCache: PerfOptions.CacheMode? = PerfOptions.cache
    @Published private(set) var runNetwork: NetworkProfile = .launchDefault

    private(set) var t0: Double = 0
    /// Process-level marks recorded before the first run (e.g. app.init); kept in run 1.
    private var preRunEntries: [Entry] = []
    private var runReason = ""
    private var summaryScheduled = false
    private var timeoutWork: DispatchWorkItem?
    /// Fetch calls seen inside the WebView, keyed by the script's request id.
    private var fetches: [Int: (url: String, method: String, start: Double, end: Double?, status: Int?, error: String?)] = [:]
    private let processStart: Double? = LoadTracer.processStartEpochMs()

    static let messageName = "ketchPerf"
    private static let settleAfterPaintSeconds = 3.0
    private static let runTimeoutSeconds = 60.0

    static func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

    // MARK: - Run lifecycle

    /// Starts a new timeline. Call immediately before `KetchSDK.create` or `KetchUI.reload`.
    func beginRun(_ reason: String, cache: PerfOptions.CacheMode? = PerfOptions.cache) {
        let network = NetworkShaper.shared.profile
        onMain {
            self.timeoutWork?.cancel()
            self.runNumber += 1
            self.runReason = reason
            self.runCache = cache
            self.runNetwork = network
            self.t0 = Self.nowMs()
            self.entries = []
            self.fetches = [:]
            self.milestones = []
            self.summaryScheduled = false
            if self.runNumber == 1 {
                if let processStart = self.processStart {
                    self.entries.append(Entry(t: processStart, source: "app", name: "app process started"))
                }
                self.entries.append(contentsOf: self.preRunEntries)
                self.preRunEntries = []
            }
            self.add(Entry(t: self.t0, source: "app", name: "t0: \(reason) called"))

            let timeout = DispatchWorkItem { [weak tracer = self] in
                tracer?.finishRun(note: "no experience painted within \(Int(Self.runTimeoutSeconds))s")
            }
            self.timeoutWork = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.runTimeoutSeconds, execute: timeout)
        }
    }

    func mark(_ name: String, _ detail: String? = nil, source: String = "app") {
        let t = Self.nowMs()
        onMain { self.add(Entry(t: t, source: source, name: name, detail: detail)) }
    }

    /// Records a KetchEventListener callback as "<name> fired".
    func listener(_ name: String, _ detail: String? = nil) {
        mark("\(name) fired", detail, source: "event")
    }

    /// Pass as `KetchUI(…, webViewConfigurator:)`. Runs for the initial WebView and every reload.
    func configure(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(WeakMessageHandler(self), name: Self.messageName)
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        mark("WebView configured (tracer script attached)")
    }

    // MARK: - Recording

    private func add(_ entry: Entry) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard runNumber > 0 else {
            preRunEntries.append(entry)
            print("[KetchPerf] (before t0) \(entry.source) \(entry.name)")
            return
        }
        entries.append(entry)
        let span = entry.end.map { String(format: " → %@ (%.0f ms)", fmt($0 - t0), $0 - entry.t) } ?? ""
        print("[KetchPerf] \(fmt(entry.t - t0)) \(entry.source) \(entry.name)\(span)\(entry.detail.map { "  \($0)" } ?? "")")
        milestones = computeMilestones()

        if entry.name == "banner visible" && !summaryScheduled {
            summaryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleAfterPaintSeconds) { [weak self] in
                self?.finishRun(note: nil)
            }
        }
    }

    private func handle(message body: [String: Any]) {
        guard let kind = body["kind"] as? String else { return }
        let t = body["t"] as? Double ?? Self.nowMs()
        let detail = body["detail"] as? String

        switch kind {
        case "mark":
            add(Entry(t: t, source: "webview", name: (body["name"] as? String) ?? "?", detail: detail))

        case "resource":
            let url = body["name"] as? String ?? ""
            var parts: [String] = []
            if let initiator = body["initiator"] as? String { parts.append(initiator) }
            if let size = body["transferSize"] as? Double, size > 0 { parts.append(String(format: "%.1f KB", size / 1024)) }
            else { parts.append("size n/a") }
            if let deliveryType = body["deliveryType"] as? String { parts.append("delivery=\(deliveryType.isEmpty ? "network" : deliveryType)") }
            var status = (body["status"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            if let match = fetches.first(where: { $0.value.url == url && $0.value.end != nil }) {
                parts.append(match.value.method)
                status = status ?? match.value.status
                fetches.removeValue(forKey: match.key)
            }
            if let status { parts.append("HTTP \(status)") }
            parts.append(url)
            add(Entry(t: t, end: body["end"] as? Double, source: "network", name: Self.label(forURL: url) + " network call",
                      detail: parts.joined(separator: "  ")))

        case "fetchStart":
            guard let id = body["id"] as? Int else { return }
            fetches[id] = (body["url"] as? String ?? "", body["method"] as? String ?? "GET", t, nil, nil, nil)

        case "fetchEnd":
            guard let id = body["id"] as? Int, var fetch = fetches[id] else { return }
            fetch.end = body["end"] as? Double
            fetch.status = body["status"] as? Int
            fetch.error = body["error"] as? String
            fetches[id] = fetch
            if let error = fetch.error {
                add(Entry(t: fetch.start, end: fetch.end, source: "network", name: Self.label(forURL: fetch.url) + " network call failed",
                          detail: "\(fetch.method)  \(error)  \(fetch.url)"))
                fetches.removeValue(forKey: id)
            }

        default:
            break
        }
    }

    private func finishRun(note: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        timeoutWork?.cancel()

        // Requests that started but never completed (resource timing only reports completions).
        for fetch in fetches.values where fetch.end == nil {
            entries.append(Entry(t: fetch.start, source: "network", name: Self.label(forURL: fetch.url) + " network call never finished",
                                 detail: "\(fetch.method)  \(fetch.url)"))
        }
        fetches = [:]

        let sorted = entries.sorted { $0.t < $1.t }
        var lines: [String] = []
        let device = "\(PerfOptions.deviceDescription) (\(Self.machineName()))"
        let conditions = "\(runNetwork.title) network (latency \(runNetwork.latencyDescription), bandwidth \(runNetwork.bandwidthDescription)), cache \(runCache?.rawValue ?? "not cleared")"
        lines.append("===== run \(runNumber): \(runReason)\(PerfOptions.label.isEmpty ? "" : " [\(PerfOptions.label)]") — \(device) =====")
        lines.append("conditions: \(conditions)")
        lines.append(pad("start", 9) + " " + pad("end", 7) + " " + pad("took", 7) + "  "
                     + pad("source", 8, right: true) + "  what happened   (all ms; start/end from t0)")
        for entry in sorted {
            let end = entry.end.map { fmt($0 - t0) } ?? ""
            let duration = entry.end.map { String(format: "%.0f", $0 - entry.t) } ?? ""
            lines.append(pad(fmt(entry.t - t0), 9) + " " + pad(end, 7) + " " + pad(duration, 7) + "  "
                         + pad(entry.source, 8, right: true) + "  " + entry.name
                         + (entry.detail.map { "  \($0)" } ?? ""))
        }
        lines.append("----- milestones (ms from t0; network calls = when the response finished) -----")
        for milestone in computeMilestones() {
            lines.append("  " + pad(milestone.name, 32, right: true) + " " + pad(milestone.offset.map { fmt($0) } ?? "—", 7))
        }
        if let note { lines.append("note: \(note)") }
        lines.append("===== end run \(runNumber) =====")
        lines.forEach { print("[KetchPerf] \($0)") }

        writeJSON(sorted: sorted, device: device, note: note)
    }

    // MARK: - Milestones

    private func computeMilestones() -> [Milestone] {
        func first(_ predicate: (Entry) -> Bool, useEnd: Bool = false) -> Double? {
            entries.filter(predicate).map { useEnd ? ($0.end ?? $0.t) : $0.t }.min().map { $0 - t0 }
        }
        // Network calls are timed by when the response finished; everything else by when it happened.
        func at(_ name: String) -> Milestone {
            Milestone(name: name, offset: first({ $0.name == name }, useEnd: name.hasSuffix(" network call")))
        }

        // Typical order of a first-launch load.
        return [
            Milestone(name: "t0: SDK created", offset: first { $0.name.hasPrefix("t0:") }),
            at("WebView page load started"),
            at("boot.js network call"),
            at("ketch-sdk.js network call"),
            at("ip network call"),
            at("config.json network call"),
            at("onJurisdictionUpdated fired"),
            at("consent get network call"),
            at("consent update network call"),
            at("onConsentUpdated fired"),
            at("onWillShowExperience fired"),
            at("WebView on screen"),
            at("onHasShownExperience fired"),
            at("banner visible"),
        ]
    }

    // MARK: - Helpers

    static func label(forURL url: String) -> String {
        guard let components = URLComponents(string: url) else { return url }
        let path = components.path
        if path.hasSuffix("/boot.js") { return "boot.js" }
        if path.hasSuffix("/config.json") || path.contains("/config/") { return "config.json" }
        if path.hasSuffix("/ip") { return "ip" }
        if path.contains("/consent/") && path.hasSuffix("/get") { return "consent get" }
        if path.contains("/consent/") && path.hasSuffix("/update") { return "consent update" }
        return (path as NSString).lastPathComponent.isEmpty ? (components.host ?? url) : (path as NSString).lastPathComponent
    }

    private func fmt(_ ms: Double) -> String { String(format: "%+.0f", ms) }

    private func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let fill = String(repeating: " ", count: max(0, width - text.count))
        return right ? text + fill : fill + text
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func writeJSON(sorted: [Entry], device: String, note: String?) {
        struct RunFile: Codable {
            let run: Int
            let reason: String
            let label: String
            let device: String
            let network: String
            let cache: String
            let t0: Double
            let note: String?
            let entries: [Entry]
            /// In timeline order; `ms` is nil when the milestone never happened.
            let milestones: [MilestoneValue]
        }
        struct MilestoneValue: Codable { let name: String; let ms: Double? }
        let milestones = computeMilestones().map { MilestoneValue(name: $0.name, ms: $0.offset) }
        let file = RunFile(run: runNumber, reason: runReason, label: PerfOptions.label, device: device,
                           network: runNetwork.rawValue, cache: runCache?.rawValue ?? "not cleared", t0: t0, note: note, entries: sorted, milestones: milestones)
        do {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ketch-perf")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("run-\(Int(t0))-\(runNumber).json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(file).write(to: url)
            print("[KetchPerf] wrote \(url.path)")
        } catch {
            print("[KetchPerf] failed to write JSON: \(error)")
        }
    }

    private static func processStartEpochMs() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) * 1000 + Double(start.tv_usec) / 1000
    }

    private static func machineName() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}

extension LoadTracer: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        handle(message: body)
    }
}

/// WKUserContentController retains its handlers; this keeps the tracer out of that cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

// MARK: - Script injected into the SDK's WebView at document start

private extension LoadTracer {
    /// ES2015 only, so it runs on the oldest WebKit the SDK supports.
    static let pageScript = """
    (function () {
      if (window.__ketchPerfInstalled) return;
      window.__ketchPerfInstalled = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageName);
      if (!handler) return;
      var origin = performance.timeOrigin || performance.timing.navigationStart;
      function now() { return origin + performance.now(); }
      function abs(x) { return x > 0 ? origin + x : null; }
      function post(m) { try { handler.postMessage(m); } catch (e) {} }
      function mark(name, detail) { post({ kind: 'mark', name: name, t: now(), detail: detail || null }); }

      mark('WebView page load started', 'WebView ' + (document.visibilityState === 'visible' ? 'on' : 'off') + ' screen');

      // One entry per completed request (scripts, fetch, XHR, fonts, images). Cross-origin
      // responses without Timing-Allow-Origin expose only start/end: no DNS/TLS/TTFB phases,
      // no sizes, and no way to tell a cache hit from a network fetch.
      try {
        new PerformanceObserver(function (list) {
          list.getEntries().forEach(function (e) {
            post({ kind: 'resource', name: e.name, initiator: e.initiatorType,
                   t: abs(e.startTime), end: abs(e.responseEnd),
                   transferSize: e.transferSize || 0, status: e.responseStatus || 0,
                   deliveryType: 'deliveryType' in e ? e.deliveryType : null });
          });
        }).observe({ type: 'resource', buffered: true });
      } catch (e) { mark('resource timing unavailable', String(e)); }

      // fetch: method, status, failures, and requests that never complete.
      if (window.fetch) {
        var nativeFetch = window.fetch;
        var nextId = 1;
        window.fetch = function (input, init) {
          var id = nextId++;
          var url = typeof input === 'string' ? input : (input && input.url) || String(input);
          var method = (init && init.method) || (input && input.method) || 'GET';
          post({ kind: 'fetchStart', id: id, url: url, method: method, t: now() });
          return nativeFetch.apply(this, arguments).then(function (response) {
            post({ kind: 'fetchEnd', id: id, end: now(), status: response.status });
            return response;
          }, function (error) {
            post({ kind: 'fetchEnd', id: id, end: now(), error: String(error) });
            throw error;
          });
        };
      }

      document.addEventListener('DOMContentLoaded', function () { mark('WebView page parsed (DOMContentLoaded)'); });
      window.addEventListener('load', function () { mark('WebView page load event'); });
      document.addEventListener('visibilitychange', function () {
        mark(document.visibilityState === 'visible' ? 'WebView on screen' : 'WebView off screen');
      });

      // Experience render: lanyard mounts into #lanyard_root; banner buttons or the preference
      // panel mean real content is in the DOM. Painted = two animation frames after that content
      // exists while the WebView is visible (frames don't run while it is off-window).
      var mountedSeen = false, contentSeen = false;
      var contentSelector = '[id^="ketch-banner-button-"], #ketch-preference-panel, [id^="ketch-modal"]';
      function waitForPaint() {
        if (document.visibilityState !== 'visible') {
          document.addEventListener('visibilitychange', function onVisible() {
            if (document.visibilityState !== 'visible') return;
            document.removeEventListener('visibilitychange', onVisible);
            waitForPaint();
          });
          return;
        }
        requestAnimationFrame(function () {
          requestAnimationFrame(function () {
            mark('banner visible', 'first frame drawn with the banner, viewport ' + window.innerWidth + 'x' + window.innerHeight);
          });
        });
      }
      var observer = new MutationObserver(function () {
        if (!mountedSeen) {
          var root = document.getElementById('lanyard_root');
          if (root && root.firstElementChild) {
            mountedSeen = true;
            mark('experience container added to page', root.firstElementChild.id || root.firstElementChild.tagName);
          }
        }
        if (!contentSeen) {
          var content = document.querySelector(contentSelector);
          if (content) {
            contentSeen = true;
            mark('banner rendered in page', '#' + content.id);
            waitForPaint();
          }
        }
        if (mountedSeen && contentSeen) observer.disconnect();
      });
      observer.observe(document, { childList: true, subtree: true });
    })();
    """
}
