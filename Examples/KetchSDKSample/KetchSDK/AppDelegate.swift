//
//  AppDelegate.swift
//  KetchSDK
//

import SwiftUI
import KetchSDK

import WebKit

@main
struct MyApplication: App {
    /// With `-KetchPerfCache cold|warm`, the SDK starts only after WebKit data is cleared.
    @State private var webDataReady = PerfOptions.websiteDataTypesToRemove.isEmpty

    init() {
        LoadTracer.shared.mark("app started (App.init)")
    }

    var body: some Scene {
        WindowGroup {
            if webDataReady {
                ContentView()
            } else {
                Color.white.task {
                    let store = WKWebsiteDataStore.default()
                    await store.removeData(ofTypes: PerfOptions.websiteDataTypesToRemove, modifiedSince: .distantPast)
                    print("[KetchPerf] cleared WebKit data (\(PerfOptions.cache?.rawValue ?? "none") cache mode)")
                    webDataReady = true
                }
            }
        }
    }
}
