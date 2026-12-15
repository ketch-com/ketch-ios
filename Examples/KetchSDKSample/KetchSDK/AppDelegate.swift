//
//  AppDelegate.swift
//  KetchSDK
//

import SwiftUI
import KetchSDK

import WebKit

@main
struct MyApplication: App {
    /// The SDK starts only after the network shaper is listening and, with
    /// `-KetchPerfCache cold|warm`, WebKit data is cleared.
    @State private var ready = false

    init() {
        LoadTracer.shared.mark("app started (App.init)")
    }

    var body: some Scene {
        WindowGroup {
            if ready {
                ContentView()
            } else {
                Color.white.task {
                    await NetworkShaper.shared.start()
                    let types = PerfOptions.websiteDataTypesToRemove
                    if !types.isEmpty {
                        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)
                        print("[KetchPerf] cleared WebKit data (\(PerfOptions.cache?.rawValue ?? "none") cache mode)")
                    }
                    ready = true
                }
            }
        }
    }
}
