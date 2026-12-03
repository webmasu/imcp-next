import CoreLocation
import Foundation
import OSLog
import Ontology

private let log = Logger.service("location")

final class LocationService: NSObject, Service, CLLocationManagerDelegate {
    private let locationManager = {
        let manager = CLLocationManager()
        manager.activityType = .other
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = true
        return manager
    }()
    private var latestLocation: CLLocation?
    /// Whether the updates that `init` started still run.
    /// While they do, the latest fix is current; on-demand fetches leave them running.
    private var isTracking = false
    /// On-demand fetches in progress; the last one to finish stops the updates they started.
    @MainActor private var activeFetches = 0
    @MainActor private var authorizationTask: Task<Void, Error>?
    @MainActor private var authorizationContinuation: CheckedContinuation<Void, Error>?

    /// How old a fix can be and still count as the current location when the updates from `init` don't run.
    private static let maximumLocationAge: TimeInterval = 120

    static let shared = LocationService()

    override init() {
        log.debug("Initializing location service")

        super.init()
        locationManager.delegate = self

        // Check authorization status first to avoid any permission prompts
        if isAuthorized && CLLocationManager.locationServicesEnabled() {
            log.debug("Starting location updates with existing authorization...")
            locationManager.startUpdatingLocation()
            isTracking = true
        }
    }

    deinit {
        log.info("Deinitializing location service, stopping updates...")
        locationManager.stopUpdatingLocation()
    }

    var isActivated: Bool {
        get async {
            return isAuthorized
        }
    }

    private var isAuthorized: Bool {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        default:
            return false
        }
    }

    /// A place at the current location, for display in the setup wizard.
    struct CurrentPlace {
        let city: String
        let region: String
        let coordinate: CLLocationCoordinate2D

        var displayName: String {
            region.isEmpty ? city : "\(city), \(region)"
        }
    }

    /// The current place, using this service's location manager and a geocoder.
    ///
    /// The wizard shows the result and stores nothing.
    func currentPlace() async throws -> CurrentPlace {
        try await activate()

        guard let location = try await currentLocation(timeout: nil) else {
            throw NSError(
                domain: "LocationServiceError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to get location"]
            )
        }

        let geocoder = CLGeocoder()
        let placemarks = try await withTaskCancellationHandler {
            try await geocoder.reverseGeocodeLocation(location)
        } onCancel: {
            geocoder.cancelGeocode()
        }
        guard let placemark = placemarks.first else {
            throw NSError(
                domain: "LocationServiceError",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "No place found for location"]
            )
        }

        return CurrentPlace(
            city: placemark.locality ?? placemark.name ?? "your area",
            region: placemark.administrativeArea ?? "",
            coordinate: location.coordinate
        )
    }

    /// The current location: the latest fix if it is current, or else a new fix.
    ///
    /// Waits up to `timeout` for a new fix, or until cancelled when `timeout` is nil,
    /// and returns nil if none arrives in time.
    /// Delegate callbacks arrive on the main thread, so this runs there too.
    @MainActor
    private func currentLocation(
        timeout: Duration?,
        accuracy: CLLocationAccuracy? = nil
    ) async throws -> CLLocation? {
        if let location = latestLocation, isCurrent(location) { return location }

        if let accuracy { locationManager.desiredAccuracy = accuracy }
        activeFetches += 1
        locationManager.startUpdatingLocation()
        // Stop the updates on every exit, including cancellation,
        // but leave running the ones that `init` started and other fetches still need.
        defer {
            activeFetches -= 1
            if activeFetches == 0, !isTracking { locationManager.stopUpdatingLocation() }
        }

        let clock = ContinuousClock()
        let deadline = timeout.map { clock.now + $0 }
        while true {
            if let location = latestLocation, isCurrent(location) { return location }
            if let deadline, clock.now >= deadline { return nil }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether a fix stands for the current location.
    /// While the updates from `init` run, the latest fix is the newest that Core Location has,
    /// however old, because a Mac that stays put may get no new fixes.
    /// Without them, an old fix may be from another place.
    @MainActor
    private func isCurrent(_ location: CLLocation) -> Bool {
        isTracking || Date().timeIntervalSince(location.timestamp) < Self.maximumLocationAge
    }

    @MainActor
    func activate() async throws {
        if let authorizationTask {
            return try await authorizationTask.value
        }

        let task = Task { try await self.requestAuthorization() }
        authorizationTask = task
        defer { authorizationTask = nil }
        try await task.value
    }

    @MainActor
    private func requestAuthorization() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            self.authorizationContinuation = continuation
            locationManager.delegate = self

            // Check current authorization status first
            let status = locationManager.authorizationStatus
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                // Already authorized, resume immediately
                log.debug("Location access authorized")
                continuation.resume()
                self.authorizationContinuation = nil
            case .denied, .restricted:
                // Already denied, throw error immediately
                log.error("Location access denied")
                continuation.resume(
                    throwing: NSError(
                        domain: "LocationServiceError",
                        code: 7,
                        userInfo: [NSLocalizedDescriptionKey: "Location access denied"]
                    )
                )
                self.authorizationContinuation = nil
            case .notDetermined:
                // Need to request authorization
                log.debug("Requesting location access")
                locationManager.requestWhenInUseAuthorization()
            @unknown default:
                // Handle unknown future cases
                log.error("Unknown location authorization status")
                continuation.resume(
                    throwing: NSError(
                        domain: "LocationServiceError",
                        code: 8,
                        userInfo: [NSLocalizedDescriptionKey: "Unknown authorization status"]
                    )
                )
                self.authorizationContinuation = nil
            }
        }
    }

    var tools: [Tool] {
        Tool(
            name: "location_current",
            description: "Get the user's current location",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Current Location",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.activate()

            guard
                let location = try await self.currentLocation(
                    timeout: .seconds(10),
                    accuracy: kCLLocationAccuracyHundredMeters
                )
            else {
                throw NSError(
                    domain: "LocationServiceError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to get location"]
                )
            }
            return GeoCoordinates(location)
        }

        Tool(
            name: "location_geocode",
            description: """
                Convert a postal address to geographic coordinates.
                Place names can resolve to unrelated street addresses.
                Use maps_search for place names, businesses, and landmarks.
                """,
            inputSchema: .object(
                properties: [
                    "address": .string(
                        description: "Postal address to geocode"
                    )
                ],
                required: ["address"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Geocode Address",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard let address = arguments["address"]?.stringValue else {
                throw NSError(
                    domain: "LocationServiceError",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid address"]
                )
            }

            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Value, Error>) in
                let geocoder = CLGeocoder()

                geocoder.geocodeAddressString(address) { placemarks, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }

                    guard let placemark = placemarks?.first, let location = placemark.location
                    else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "LocationServiceError",
                                code: 4,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "No location found for address"
                                ]
                            )
                        )
                        return
                    }

                    var result: [String: Value] = [
                        "@context": .string("https://schema.org"),
                        "@type": .string("Place"),
                        "geo": .object([
                            "latitude": .double(location.coordinate.latitude),
                            "longitude": .double(location.coordinate.longitude),
                        ]),
                    ]

                    // Add address components if available
                    if let name = placemark.name {
                        result["name"] = .string(name)
                    }

                    var addressComponents: [String: Value] = [:]

                    if let thoroughfare = placemark.thoroughfare {
                        addressComponents["streetAddress"] = .string(thoroughfare)
                    }

                    if let locality = placemark.locality {
                        addressComponents["addressLocality"] = .string(locality)
                    }

                    if let administrativeArea = placemark.administrativeArea {
                        addressComponents["addressRegion"] = .string(administrativeArea)
                    }

                    if let postalCode = placemark.postalCode {
                        addressComponents["postalCode"] = .string(postalCode)
                    }

                    if let country = placemark.country {
                        addressComponents["addressCountry"] = .string(country)
                    }

                    if !addressComponents.isEmpty {
                        result["address"] = .object(addressComponents)
                    }

                    continuation.resume(returning: .object(result))
                }
            }
        }

        Tool(
            name: "location_reverse-geocode",
            description: "Convert geographic coordinates to an address",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                ],
                required: ["latitude", "longitude"]
            ),
            annotations: .init(
                title: "Reverse Geocode Location",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard let latitude = arguments["latitude"]?.doubleValue,
                let longitude = arguments["longitude"]?.doubleValue
            else {
                log.error("Invalid coordinates")
                throw NSError(
                    domain: "LocationServiceError",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid coordinates"]
                )
            }

            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Value, Error>) in
                let location = CLLocation(latitude: latitude, longitude: longitude)
                let geocoder = CLGeocoder()

                geocoder.reverseGeocodeLocation(location) { placemarks, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }

                    guard let placemark = placemarks?.first else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "LocationServiceError",
                                code: 6,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "No address found for location"
                                ]
                            )
                        )
                        return
                    }

                    var result: [String: Value] = [
                        "@context": .string("https://schema.org"),
                        "@type": .string("Place"),
                        "geo": .object([
                            "latitude": .double(latitude),
                            "longitude": .double(longitude),
                        ]),
                    ]

                    // Add address components if available
                    if let name = placemark.name {
                        result["name"] = .string(name)
                    }

                    var addressComponents: [String: Value] = [:]

                    if let thoroughfare = placemark.thoroughfare {
                        addressComponents["streetAddress"] = .string(thoroughfare)
                    }

                    if let locality = placemark.locality {
                        addressComponents["addressLocality"] = .string(locality)
                    }

                    if let administrativeArea = placemark.administrativeArea {
                        addressComponents["addressRegion"] = .string(administrativeArea)
                    }

                    if let postalCode = placemark.postalCode {
                        addressComponents["postalCode"] = .string(postalCode)
                    }

                    if let country = placemark.country {
                        addressComponents["addressCountry"] = .string(country)
                    }

                    if !addressComponents.isEmpty {
                        result["address"] = .object(addressComponents)
                    }

                    continuation.resume(returning: .object(result))
                }
            }
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        log.debug("Location manager did update locations")
        if let location = locations.last {
            self.latestLocation = location
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        log.error("Location manager failed with error: \(error.localizedDescription)")
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        // Paused updates don't resume on their own, so the latest fix may stop being current.
        // Fetches then start the updates again.
        isTracking = false
    }

    func locationManager(
        _ manager: CLLocationManager,
        didChangeAuthorization status: CLAuthorizationStatus
    ) {
        Task { @MainActor in
            self.completeAuthorization(status)
        }
    }

    @MainActor
    private func completeAuthorization(_ status: CLAuthorizationStatus) {
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            log.debug("Location access authorized")
            authorizationContinuation?.resume()
            authorizationContinuation = nil
        case .denied, .restricted:
            log.error("Location access denied")
            authorizationContinuation?.resume(
                throwing: NSError(
                    domain: "LocationServiceError",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Location access denied"]
                )
            )
            authorizationContinuation = nil
        case .notDetermined:
            log.debug("Location access not determined")
            // Wait for the user to make a choice
            break
        @unknown default:
            log.error("Unknown location authorization status")
            authorizationContinuation?.resume(
                throwing: NSError(
                    domain: "LocationServiceError",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Unknown authorization status"]
                )
            )
            authorizationContinuation = nil
        }
    }
}
