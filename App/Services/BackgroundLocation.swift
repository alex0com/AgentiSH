import CoreLocation
import Foundation
import Observation
import UIKit

/// Keeps the app, and with it the project's Linux, running after it leaves the screen: while Linux
/// sets up or runs (and Settings → Linux → Keep Running in the Background is on), coarse location
/// updates run with background updates allowed, so iOS doesn't suspend the app. No location is
/// used or stored. Adapted from Swipterm's host location ("caffeinate").
@MainActor
@Observable
final class BackgroundLocation: NSObject {
    private(set) var authorization: CLAuthorizationStatus
    /// Location updates keep the app running in the background now.
    private(set) var isKeepingBackgroundAlive = false {
        didSet {
            guard isKeepingBackgroundAlive != oldValue else { return }
            onBackgroundKeepAliveChange?()
        }
    }

    /// The user just turned location access down when asked.
    var isPresentingDeniedAlert = false
    @ObservationIgnored var onBackgroundKeepAliveChange: (@MainActor () -> Void)?

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var isEnabled = true
    @ObservationIgnored private var isUpdating = false
    @ObservationIgnored private var isContainerActive = false
    @ObservationIgnored private var requestedAlwaysUpgrade = false

    override init() {
        authorization = manager.authorizationStatus
        super.init()
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
        manager.delegate = self
    }

    /// Location access is off for this app (Settings → Privacy → Location Services).
    var isDenied: Bool { authorization == .denied || authorization == .restricted }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        reconcile()
    }

    func updateContainerActive(_ isActive: Bool) {
        guard isContainerActive != isActive else { return }
        isContainerActive = isActive
        reconcile()
    }

    /// Starts or stops the updates for the current state. Also called when the app becomes active,
    /// where authorization can be asked for (updates can't start in the background with When In Use).
    func reconcile() {
        let inBackground = UIApplication.shared.applicationState == .background
        let wantsUpdate = isEnabled && isContainerActive
        if wantsUpdate, !inBackground {
            switch authorization {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse:
                requestAlwaysIfNeeded()
            default:
                break
            }
        }

        let hasAuthorization = authorization == .authorizedAlways || authorization == .authorizedWhenInUse
        let canStart = hasAuthorization && (authorization == .authorizedAlways || isUpdating || !inBackground)

        guard wantsUpdate, canStart else {
            if isUpdating {
                manager.stopUpdatingLocation()
                isUpdating = false
            }
            if manager.allowsBackgroundLocationUpdates {
                manager.allowsBackgroundLocationUpdates = false
            }
            isKeepingBackgroundAlive = false
            return
        }

        if !manager.allowsBackgroundLocationUpdates {
            manager.allowsBackgroundLocationUpdates = true
        }
        if !isUpdating {
            manager.startUpdatingLocation()
            isUpdating = true
        }
        isKeepingBackgroundAlive = true
    }

    private func requestAlwaysIfNeeded() {
        guard !requestedAlwaysUpgrade else { return }
        requestedAlwaysUpgrade = true
        manager.requestAlwaysAuthorization()
    }

    private func handleAuthorizationUpdate() {
        let wasNotDetermined = authorization == .notDetermined
        authorization = manager.authorizationStatus
        if isDenied, wasNotDetermined {
            isPresentingDeniedAlert = true
        }
        reconcile()
    }
}

extension BackgroundLocation: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        MainActor.assumeIsolated {
            handleAuthorizationUpdate()
        }
    }

    nonisolated func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}

    nonisolated func locationManager(_: CLLocationManager, didFailWithError error: any Error) {
        guard (error as? CLError)?.code == .denied else { return }
        MainActor.assumeIsolated {
            handleAuthorizationUpdate()
        }
    }
}
