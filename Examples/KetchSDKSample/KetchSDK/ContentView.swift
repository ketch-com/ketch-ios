//
//  ContentView.swift
//  KetchSDK
//

import SwiftUI
import KetchSDK
import WebKit
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif

/// The single place a developer edits sample configuration. Both the SDK init and the
/// read-only Info panel read from this.
struct SampleConfig {
    let organizationCode: String
    let propertyCode: String
    let environmentCode: String
    let language: String
    let jurisdiction: String
    let region: String
    let identities: [Ketch.Identity]
    let apiRegion: APIRegion

    static let `default` = SampleConfig(
        organizationCode: "ketch_samples",
        propertyCode: "ios",
        environmentCode: "production",
        language: "en",
        jurisdiction: "",
        region: "",
        identities: [
            Ketch.Identity(key: "email", value: "test@example.com")
        ],
        apiRegion: .us
    ).withPerfOptions()

    /// `-KetchPerfFreshIdentity YES` swaps each identity value for a new UUID, so the server
    /// has no stored consent and the banner shows on every launch.
    private func withPerfOptions() -> SampleConfig {
        guard PerfOptions.freshIdentity else { return self }
        return SampleConfig(
            organizationCode: organizationCode, propertyCode: propertyCode, environmentCode: environmentCode,
            language: language, jurisdiction: jurisdiction, region: region,
            identities: identities.map { Ketch.Identity(key: $0.key, value: UUID().uuidString.lowercased()) },
            apiRegion: apiRegion
        )
    }
}

struct ContentView: View {
    private let config = SampleConfig.default

    @StateObject var ketchUI: KetchUI
    @StateObject private var info: SampleInfoState
    @ObservedObject private var tracer = LoadTracer.shared
    @ObservedObject private var shaper = NetworkShaper.shared
    /// Identities sent on reload; a load test started in the app replaces them with fresh ones.
    @State private var runIdentities = SampleConfig.default.identities

    private let listener = SampleEventListener()

    init() {
        let config = SampleConfig.default

        let info = SampleInfoState(jurisdiction: config.jurisdiction, region: config.region)
        listener.info = info
        _info = StateObject(wrappedValue: info)

        LoadTracer.shared.beginRun("KetchSDK.create")  // t0
        let ketch = KetchSDK.create(
            organizationCode: config.organizationCode,
            propertyCode: config.propertyCode,
            environmentCode: config.environmentCode,
            identities: config.identities
        )
        LoadTracer.shared.mark("KetchSDK.create returned", config.identities.map { "\($0.key)=\($0.value)" }.joined(separator: ","))

        let ketchUI = KetchUI(
            ketch: ketch,
            experienceOptions: [.logLevel(.trace)],
            webViewConfigurator: { configuration in
                LoadTracer.shared.configure(configuration)
                NetworkShaper.shared.configure(configuration)
            }
        )
        ketchUI.eventListener = listener
        LoadTracer.shared.mark("KetchUI created (WebView created, page load requested)")

        _ketchUI = StateObject(wrappedValue: ketchUI)
    }

    @State private var selectedTabs: Set<KetchUI.ExperienceOption.PreferencesTab> = Set([.overviewTab, .consentsTab, .subscriptionsTab, .rightsTab])
    @State private var selectedTab = KetchUI.ExperienceOption.PreferencesTab.overviewTab

    @State private var headlessJurisdiction = ""
    @State private var triggerResult = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading) {
                Text("Info")
                    .font(.title2)

                VStack(alignment: .leading, spacing: 6) {
                    infoRow("Org Code", config.organizationCode)
                    infoRow("Property", config.propertyCode)
                    infoRow("Environment", config.environmentCode)
                    infoRow("Language", config.language)
                    infoRow("Jurisdiction", display(info.jurisdiction))
                    infoRow("Region", display(info.region))
                }
                .padding(.top, 8)
                .padding(.bottom, 16)

                loadTest
                    .padding(.bottom, 16)

                loadTimeline
                    .padding(.bottom, 16)

                Text("Preference Options")
                    .font(.title2)

                Text("Options that only apply to the preference experience")
                    .font(.footnote)
                    .foregroundStyle(Color.gray)
                    .padding(.bottom, 8)

                Text("Allowed Tabs")
                    .font(.subheadline)
                HStack {
                    checkbox(tab: .overviewTab, title: "Overview")
                    checkbox(tab: .consentsTab, title: "Consent")
                    checkbox(tab: .subscriptionsTab, title: "Subscriptions")
                    checkbox(tab: .rightsTab, title: "Rights")
                }
                .padding(.bottom, 8)

                Text("Initial Tab")
                    .font(.subheadline)
                HStack {
                    tabButton(tab: .overviewTab, title: "Overview")
                    tabButton(tab: .consentsTab, title: "Consent")
                    tabButton(tab: .subscriptionsTab, title: "Subscriptions")
                    tabButton(tab: .rightsTab, title: "Rights")
                }
                .padding(.bottom, 16)

                Text("Actions")
                    .font(.title2)

                Text("Trigger some SDK funcionality")
                    .font(.footnote)
                    .foregroundStyle(Color.gray)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 12)], alignment: .leading, spacing: 12) {
                    Button("Reload") {
                        LoadTracer.shared.beginRun("KetchUI.reload")
                        ketchUI.reload(with: makeParameters)
                    }

                    Button("Consent") {
                        showConsent()
                    }

                    Button("Preferences") {
                        showPreferences()
                    }

                    Button("Trigger") {
                        triggerFunctionTapped()
                    }

                    Button("Privacy Strings") {
                        showPrivacyStrings()
                    }

                    Button("Apply CSS") {
                        applyCSS()
                    }

                    #if canImport(AppTrackingTransparency)
                    if #available(iOS 14, *) {
                        Button("Request ATT") {
                            requestATT()
                        }
                    }
                    #endif
                }
                .padding(.vertical)

                if !triggerResult.isEmpty {
                    infoRow("Trigger Result", triggerResult)
                }

                Text("Headless SDK")
                    .font(.title2)

                Text("Calls the pre-WebView headless API directly")
                    .font(.footnote)
                    .foregroundStyle(Color.gray)
                    .padding(.bottom, 8)

                Button("Get Jurisdiction") {
                    getJurisdictionTapped()
                }
                .padding(.bottom, 8)

                if !headlessJurisdiction.isEmpty {
                    infoRow("Headless Jurisdiction", headlessJurisdiction)
                }

                Spacer()
            }
            .padding()
            .background(.white)
        }
        .background(.white)
        .ketchView(model: $ketchUI.webPresentationItem)
        .onReceive(ketchUI.$webPresentationItem.dropFirst()) { item in
            LoadTracer.shared.mark(item == nil ? "SDK removed the experience view" : "SDK added the experience view")
        }
        .onAppear {
            refreshATTStatus(logEvent: true)
        }
    }

    var makeParameters: [KetchUI.ExperienceOption] { parameters(identities: runIdentities) }

    func parameters(identities: [Ketch.Identity]) -> [KetchUI.ExperienceOption] {
        var parameters = [KetchUI.ExperienceOption]()

        parameters.append(.organizationCode(config.organizationCode))
        parameters.append(.propertyCode(config.propertyCode))
        parameters.append(.environment(config.environmentCode))
        parameters.append(.language(code: config.language))

        if !config.jurisdiction.isEmpty {
            parameters.append(.jurisdiction(code: config.jurisdiction))
        }

        if !config.region.isEmpty {
            parameters.append(.region(code: config.region))
        }

        parameters.append(.ketchURL(config.apiRegion.urlString))

        identities.forEach { identity in
            parameters.append(.identity(identity))
        }

        if DevUrlOverrides.enabled {
            parameters.append(.webResourceUrlOverrides(DevUrlOverrides.forSimulator))
        }

        return parameters
    }

    /// Reloads the SDK as a first visit under `profile`: WebKit data cleared for the cache mode
    /// and new identity values, so the server has no stored consent and the banner shows.
    private func runLoadTest(_ profile: NetworkProfile) {
        shaper.profile = profile
        let cache = PerfOptions.rerunCache
        let identities = config.identities.map { Ketch.Identity(key: $0.key, value: UUID().uuidString.lowercased()) }
        runIdentities = identities
        shaper.closeConnections()
        Task { @MainActor in
            await WKWebsiteDataStore.default().removeData(ofTypes: PerfOptions.websiteDataTypes(toRemoveFor: cache),
                                                          modifiedSince: .distantPast)
            LoadTracer.shared.beginRun("KetchUI.reload (\(profile.title) network)", cache: cache)
            ketchUI.reload(with: parameters(identities: identities))
        }
    }

    private func showConsent() {
        var parameters = makeParameters
        parameters.append(.forceExperience(.consent))
        LoadTracer.shared.beginRun("KetchUI.reload (force consent)")
        ketchUI.reload(with: parameters)
    }

    private func showPreferences() {
        var parameters = makeParameters

        if !selectedTabs.isEmpty {
            let selectedTabsNames = selectedTabs.compactMap { $0.rawValue }
            parameters.append(.preferencesTabs(selectedTabsNames.joined(separator: ",")))

            if selectedTabs.contains(selectedTab) {
                parameters.append(.preferencesTab(selectedTab))
            }
        }

        parameters.append(.forceExperience(.preferences))
        LoadTracer.shared.beginRun("KetchUI.reload (force preferences)")
        ketchUI.reload(with: parameters)
    }

    private func showPrivacyStrings() {
        // for some reson preview is not working when this strings are all in one array
        let keys = ["IABTCF_CmpSdkID",
                    "IABTCF_CmpSdkVersion",
                    "IABTCF_PolicyVersion",
                    "IABTCF_gdprApplies",
                    "IABTCF_PublisherCC",
                    "IABTCF_PurposeOneTreatment",
                    "IABTCF_UseNonStandardTexts",
                    "IABTCF_TCString",
                    "IABTCF_VendorConsents"]

        let keys2 = ["IABTCF_VendorLegitimateInterests",
                     "IABTCF_PurposeConsents",
                     "IABTCF_PurposeLegitimateInterests",
                     "IABTCF_SpecialFeaturesOptIns",
                     "IABTCF_PublisherConsent",
                     "IABTCF_PublisherLegitimateInterests",
                     "IABTCF_PublisherCustomPurposesConsents",
                     "IABTCF_PublisherCustomPurposesLegitimateInterests",
                     "IABUSPrivacy_String"]

        let keys3 = ["IABGPP_HDR_Version",
                     "IABGPP_HDR_Sections",
                     "IABGPP_HDR_GppString",
                     "IABGPP_GppSID",
                     "IABGPP_tcfeuv2_GppSID"]

        print("\n* ----- Begin privacy strings ---- *")
        (keys + keys2 + keys3).forEach {
            print("\($0): \(UserDefaults.standard.value(forKey: $0) ?? "")")
        }
        print("* ----- End privacy strings ---- *\n")
    }

    private func applyCSS() {
        var parameters = makeParameters
        parameters.append(.css("#ketch-banner-button-primary { display: none !important; }"))
        parameters.append(.forceExperience(.consent))
        ketchUI.reload(with: parameters)
    }

    /// Calls the headless `getJurisdiction()` API directly (no WebView needed).
    private func getJurisdictionTapped() {
        print("[KetchSample] getJurisdiction() called")
        ketchUI.ketch.getJurisdiction { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let jurisdiction):
                    headlessJurisdiction = jurisdiction ?? "?"
                case .failure(let error):
                    headlessJurisdiction = "error: \(error)"
                }
                print("[KetchSample] getJurisdiction() -> \(headlessJurisdiction)")
            }
        }
    }

    /// Fires an onFunction rule trigger by custom function name. Configure a matching backend
    /// rule on the sandbox org for "demoFunction" to see an experience actually appear.
    private func triggerFunctionTapped() {
        let accepted = ketchUI.trigger(triggerName: .custom, functionName: "demoFunction")
        triggerResult = "demoFunction accepted=\(accepted)"
        print("[KetchSample] trigger('demoFunction') -> accepted=\(accepted)")
    }

    /// Reads the current ATT status from the SDK + the previously stored status from native
    /// storage and logs both. The SDK injects these into the WebView as `ketch_att` /
    /// `ketch_att_prev` on the next load/reload.
    private func refreshATTStatus(logEvent: Bool = false) {
        #if canImport(AppTrackingTransparency)
        guard logEvent else { return }
        if #available(iOS 14, *) {
            let status = KetchSDK.trackingAuthorizationStatusString()
            let prev = SampleLogging.storedAttPrev()
            print("[KetchSample] ATT: \(SampleLogging.formatAttState(current: status, previous: prev))")
        }
        #endif
    }

    private func requestATT() {
        #if canImport(AppTrackingTransparency)
        if #available(iOS 14, *) {
            ATTrackingManager.requestTrackingAuthorization { _ in
                DispatchQueue.main.async {
                    self.refreshATTStatus(logEvent: true)
                    self.ketchUI.reload(with: self.makeParameters)
                }
            }
        }
        #endif
    }
}

// MARK: - UI

fileprivate extension ContentView {
    var loadTest: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Load Test")
                .font(.title2)
            Picker("Network", selection: Binding(get: { shaper.profile }, set: { runLoadTest($0) })) {
                ForEach(NetworkProfile.allCases) { profile in
                    Text(profile.title).tag(profile)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!shaper.isSupported)

            infoRow("Device", PerfOptions.deviceDescription)
            infoRow("Meant for", shaper.profile.intendedDevice)
            infoRow("Latency", shaper.profile.latencyDescription)
            infoRow("Bandwidth", shaper.profile.bandwidthDescription)
            if !shaper.isSupported {
                Text("Network shaping needs iOS 17 or later; loads here use the device's own network.")
                    .font(.footnote)
                    .foregroundStyle(Color.gray)
            }
            Button("Run Again") {
                runLoadTest(shaper.profile)
            }
            .padding(.vertical, 4)
        }
    }

    var loadTimeline: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Load Timeline")
                .font(.title2)
            Text("Times are milliseconds since t0. \(PerfOptions.cacheDescription(tracer.runCache))")
                .font(.footnote)
                .foregroundStyle(Color.gray)
                .padding(.bottom, 4)
            ForEach(tracer.milestones) { milestone in
                HStack {
                    Text(milestone.name)
                        .font(.caption)
                    Spacer()
                    Text(milestone.offset.map { String(format: "%.0f", $0) } ?? "—")
                        .font(.caption.monospaced())
                }
            }
        }
    }

    func display(_ value: String) -> String {
        value.isEmpty ? "—" : value
    }

    func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text("\(label):")
                .font(.subheadline)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.subheadline.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func checkbox(tab: KetchUI.ExperienceOption.PreferencesTab, title: String) -> some View {
        HStack(spacing: 4) {
            Button {
                if selectedTabs.contains(tab) {
                    selectedTabs.remove(tab)
                } else {
                    selectedTabs.insert(tab)
                }
            } label: {
                Image(systemName: selectedTabs.contains(tab) ? "checkmark.square.fill" : "square")
            }
            .tint(.black)

            Text(title)
                .font(.footnote)
        }
    }

    func tabButton(tab: KetchUI.ExperienceOption.PreferencesTab, title: String) -> some View {
        HStack(spacing: 4) {
            Button {
                selectedTab = tab
            } label: {
                Image(systemName: selectedTab == tab ? "circle.fill" : "circle")
            }
            .tint(.black)

            Text(title)
                .font(.footnote)
        }
    }
}

enum APIRegion {
    case us, eu, uat

    var name: String {
        switch self {
        case .us:
            return "Prod US"
        case .eu:
            return "Prod EU"
        case .uat:
            return "UAT"
        }
    }

    var urlString: String {
        switch self {
        case .us:
            return "https://global.ketchcdn.com/web/v3"
        case .eu:
            return "https://eu.ketchcdn.com/web/v3"
        case .uat:
            return "https://dev.ketchcdn.com/web/v3"
        }
    }
}

#Preview {
    ContentView()
}
