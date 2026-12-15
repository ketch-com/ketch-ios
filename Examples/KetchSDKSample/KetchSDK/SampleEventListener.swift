//
//  SampleEventListener.swift
//  KetchSDK
//

import Foundation
import KetchSDK

final class SampleEventListener: KetchEventListener {
    /// Backs the live Info panel fields. Jurisdiction/region callbacks push into this.
    weak var info: SampleInfoState?

    func onWillShowExperience(type: KetchSDK.WillShowExperienceType) {
        print("[KetchSample] onWillShowExperience: \(type)")
        LoadTracer.shared.listener("onWillShowExperience", "\(type)")
    }

    func onHasShownExperience() {
        print("[KetchSample] onHasShownExperience")
        LoadTracer.shared.listener("onHasShownExperience")
    }

    func onShow() {
        print("[KetchSample] onShow")
        LoadTracer.shared.listener("onShow")
    }

    func onDismiss(status: KetchSDK.HideExperienceStatus) {
        print("[KetchSample] onDismiss: \(status)")
        LoadTracer.shared.listener("onDismiss", "\(status)")
    }

    func onEnvironmentUpdated(environment: String?) {
        print("[KetchSample] onEnvironmentUpdated: \(environment ?? "nil")")
        LoadTracer.shared.listener("onEnvironmentUpdated", "\(environment ?? "nil")")
    }

    func onRegionInfoUpdated(regionInfo: String?) {
        print("[KetchSample] onRegionInfoUpdated: \(regionInfo ?? "nil")")
        LoadTracer.shared.listener("onRegionInfoUpdated", "\(regionInfo ?? "nil")")
        Task { @MainActor in
            info?.region = regionInfo ?? ""
        }
    }

    func onJurisdictionUpdated(jurisdiction: String?) {
        print("[KetchSample] onJurisdictionUpdated: \(jurisdiction ?? "nil")")
        LoadTracer.shared.listener("onJurisdictionUpdated", "\(jurisdiction ?? "nil")")
        Task { @MainActor in
            info?.jurisdiction = jurisdiction ?? ""
        }
    }

    func onIdentitiesUpdated(identities: String?) {
        print("[KetchSample] onIdentitiesUpdated: \(identities ?? "nil")")
        LoadTracer.shared.listener("onIdentitiesUpdated", "\(identities ?? "nil")")
    }

    func onConsentUpdated(consent: KetchSDK.ConsentStatus) {
        print("[KetchSample] onConsentUpdated: \(SampleLogging.formatConsent(consent))")
        LoadTracer.shared.listener("onConsentUpdated", "\(SampleLogging.formatConsent(consent))")
    }

    func onError(description: String) {
        print("[KetchSample] onError: \(description)")
        LoadTracer.shared.listener("onError", "\(description)")
    }

    func onCCPAUpdated(ccpaString: String?) {
        print("[KetchSample] onCCPAUpdated: \(ccpaString ?? "nil")")
        LoadTracer.shared.listener("onCCPAUpdated", "\(ccpaString ?? "nil")")
    }

    func onTCFUpdated(tcfString: String?) {
        print("[KetchSample] onTCFUpdated: \(tcfString ?? "nil")")
        LoadTracer.shared.listener("onTCFUpdated", "\(tcfString ?? "nil")")
    }

    func onGPPUpdated(gppString: String?) {
        print("[KetchSample] onGPPUpdated: \(gppString ?? "nil")")
        LoadTracer.shared.listener("onGPPUpdated", "\(gppString ?? "nil")")
    }

    func onNativeStoragePut(key: String, value: String) {
        print("[KetchSample] onNativeStoragePut: \(key)=\(value)")
        LoadTracer.shared.listener("onNativeStoragePut", "\(key)=\(value)")
    }
}
