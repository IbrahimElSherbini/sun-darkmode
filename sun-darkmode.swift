import Darwin
import Foundation

// MARK: - Constants & Paths

private let appVersion = "1.0.0"
private let serviceLabel = "com.local.sun-darkmode"
private let ipSuccessRetryIntervalSeconds: TimeInterval = 24 * 60 * 60
private let ipVPNSkipRetryIntervalSeconds: TimeInterval = 60 * 60
private let ipFailureRetryIntervalSeconds: TimeInterval = 15 * 60
private let ipTimeoutSeconds: TimeInterval = 3.0
private let maxVPNTimeZoneDiffSeconds = 3600
private let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

private struct Paths {
    let configDir: URL
    let configFile: URL
    let stateDir: URL
    let stateFile: URL
    let binaryFile: URL
    let plistFile: URL

    init() {
        let envHome = ProcessInfo.processInfo.environment["HOME"] ?? ""
        let homePath = envHome.isEmpty ? NSHomeDirectory() : envHome
        let home = URL(fileURLWithPath: homePath, isDirectory: true)
        self.configDir = home.appendingPathComponent(".config/sun-darkmode", isDirectory: true)
        self.configFile = configDir.appendingPathComponent("config.json")
        self.stateDir = home.appendingPathComponent(
            "Library/Application Support/sun-darkmode", isDirectory: true)
        self.stateFile = stateDir.appendingPathComponent("state.json")
        self.binaryFile = home.appendingPathComponent(".local/bin/sun-darkmode")
        self.plistFile = home.appendingPathComponent(
            "Library/LaunchAgents/\(serviceLabel).plist")
    }
}

// MARK: - Models

private struct Config: Codable {
    var latitude: Double?
    var longitude: Double?
    var autoLocateViaIP: Bool
    var sunriseOffsetMinutes: Int
    var sunsetOffsetMinutes: Int

    static let defaultConfig = Config(
        latitude: nil,
        longitude: nil,
        autoLocateViaIP: false,
        sunriseOffsetMinutes: 0,
        sunsetOffsetMinutes: 0
    )

    var explicitCoordinates: Coordinates? {
        guard let lat = latitude, let lon = longitude,
            isValidLatitude(lat), isValidLongitude(lon)
        else {
            return nil
        }
        return Coordinates(latitude: lat, longitude: lon)
    }

    enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case autoLocateViaIP = "auto_locate_via_ip"
        case sunriseOffsetMinutes = "sunrise_offset_minutes"
        case sunsetOffsetMinutes = "sunset_offset_minutes"
    }

    init(
        latitude: Double?,
        longitude: Double?,
        autoLocateViaIP: Bool,
        sunriseOffsetMinutes: Int,
        sunsetOffsetMinutes: Int
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.autoLocateViaIP = autoLocateViaIP
        self.sunriseOffsetMinutes = sunriseOffsetMinutes
        self.sunsetOffsetMinutes = sunsetOffsetMinutes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Config.defaultConfig
        let lat = try container.decodeIfPresent(Double.self, forKey: .latitude)
        let lon = try container.decodeIfPresent(Double.self, forKey: .longitude)
        self.latitude = lat.flatMap { isValidLatitude($0) ? $0 : nil }
        self.longitude = lon.flatMap { isValidLongitude($0) ? $0 : nil }
        self.autoLocateViaIP =
            try container.decodeIfPresent(Bool.self, forKey: .autoLocateViaIP)
            ?? fallback.autoLocateViaIP
        self.sunriseOffsetMinutes =
            try container.decodeIfPresent(Int.self, forKey: .sunriseOffsetMinutes)
            ?? fallback.sunriseOffsetMinutes
        self.sunsetOffsetMinutes =
            try container.decodeIfPresent(Int.self, forKey: .sunsetOffsetMinutes)
            ?? fallback.sunsetOffsetMinutes
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let lat = latitude {
            try container.encode(lat, forKey: .latitude)
        } else {
            try container.encodeNil(forKey: .latitude)
        }
        if let lon = longitude {
            try container.encode(lon, forKey: .longitude)
        } else {
            try container.encodeNil(forKey: .longitude)
        }
        try container.encode(autoLocateViaIP, forKey: .autoLocateViaIP)
        try container.encode(sunriseOffsetMinutes, forKey: .sunriseOffsetMinutes)
        try container.encode(sunsetOffsetMinutes, forKey: .sunsetOffsetMinutes)
    }
}

private struct State: Codable {
    var period: String?
    var cycleDate: String?
    var updatedAt: String?
    var ipLatitude: Double?
    var ipLongitude: Double?
    var ipLocationName: String?
    var ipCheckedAt: String?
    var ipUpdatedAt: String?
    var ipLastStatus: String?
    var timeZone: String?

    enum CodingKeys: String, CodingKey {
        case period
        case cycleDate = "cycle_date"
        case updatedAt = "updated_at"
        case ipLatitude = "ip_latitude"
        case ipLongitude = "ip_longitude"
        case ipLocationName = "ip_location_name"
        case ipCheckedAt = "ip_checked_at"
        case ipUpdatedAt = "ip_updated_at"
        case ipLastStatus = "ip_last_status"
        case timeZone = "time_zone"
    }
}

private struct Coordinates: Sendable {
    let latitude: Double
    let longitude: Double
}

private struct IPLocation: Sendable {
    let coordinates: Coordinates
    let utcOffsetSeconds: Int?
    let locationName: String?
}

private enum IPLookupOutcome: Sendable {
    case success(Coordinates, String?)
    case vpnSkipped
    case failed
}

private enum LocationSource: String {
    case ipCache = "IP cache"
    case config = "config.json"
    case timezoneEstimate = "estimated from timezone"
}

private enum SolarDay {
    case normal(sunrise: Date, sunset: Date)
    case polarDay
    case polarNight
}

private struct SolarCycle {
    let period: String
    let cycleDate: String
    let day: SolarDay

    var shouldBeDark: Bool {
        period == "night"
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Helpers

private func isValidLatitude(_ value: Double) -> Bool {
    value.isFinite && (-90.0...90.0).contains(value)
}

private func isValidLongitude(_ value: Double) -> Bool {
    value.isFinite && (-180.0...180.0).contains(value)
}

private func printError(_ message: String) {
    fputs("sun-darkmode: \(message)\n", stderr)
}

private func formatISO8601(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = .current
    return formatter.string(from: date)
}

private func parseISO8601(_ string: String?) -> Date? {
    guard let string else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: string) {
        return date
    }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string)
}

private func formatLocalTime(_ date: Date, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "h:mm:ss a (HH:mm:ss zzz)"
    return formatter.string(from: date)
}

private func formatLocalDateTime(_ date: Date, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd h:mm:ss a zzz"
    return formatter.string(from: date)
}

private func formatCycleDate(_ date: Date, calendar: Calendar) -> String {
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    let year = comps.year ?? 1970
    let month = comps.month ?? 1
    let day = comps.day ?? 1
    return String(format: "%04d-%02d-%02d", year, month, day)
}

private func formatOffsetNote(_ minutes: Int) -> String {
    guard minutes != 0 else { return "" }
    let sign = minutes > 0 ? "+" : ""
    return " [offset \(sign)\(minutes) min]"
}

private func formatCoords(_ coords: Coordinates) -> String {
    String(format: "%.4f, %.4f", coords.latitude, coords.longitude)
}

private func parseUTCOffsetString(_ raw: String?) -> Int? {
    guard let raw else { return nil }
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
        of: ":", with: "")
    guard cleaned.count == 5 else { return nil }
    let signChar = cleaned.first
    guard signChar == "+" || signChar == "-" else { return nil }
    let digits = cleaned.dropFirst()
    guard let hours = Int(digits.prefix(2)), let mins = Int(digits.suffix(2)),
        (0...14).contains(hours), (0...59).contains(mins)
    else {
        return nil
    }
    let total = hours * 3600 + mins * 60
    return signChar == "-" ? -total : total
}

// MARK: - Persistence

private func loadConfig(from url: URL) -> Config {
    guard let data = try? Data(contentsOf: url) else {
        return .defaultConfig
    }
    do {
        return try JSONDecoder().decode(Config.self, from: data)
    } catch {
        printError("Warning: could not parse \(url.path); using defaults.")
        return .defaultConfig
    }
}

private func loadState(from url: URL) -> State {
    guard let data = try? Data(contentsOf: url) else {
        return State()
    }
    return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
}

private func saveConfig(_ config: Config, to paths: Paths) -> Bool {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(config) else { return false }
    do {
        try FileManager.default.createDirectory(
            at: paths.configDir, withIntermediateDirectories: true)
        try data.write(to: paths.configFile, options: .atomic)
        return true
    } catch {
        printError(
            "Warning: could not save config to \(paths.configFile.path): \(error.localizedDescription)"
        )
        return false
    }
}

// Serialize read-modify-write state updates across the menu, CLI, and background runs.
private func lockState(_ paths: Paths, quiet: Bool = false) -> Int32 {
    do {
        try FileManager.default.createDirectory(
            at: paths.stateDir, withIntermediateDirectories: true)
    } catch {
        if !quiet {
            printError("Could not prepare state directory: \(error.localizedDescription)")
        }
        return -1
    }
    let lockPath = paths.stateDir.appendingPathComponent("state.lock").path
    let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX) == 0 else {
        if fd >= 0 { close(fd) }
        if !quiet {
            printError("Could not lock state file.")
        }
        return -1
    }
    return fd
}

private func saveState(_ state: State, to paths: Paths) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(state) else { return }
    do {
        try FileManager.default.createDirectory(
            at: paths.stateDir, withIntermediateDirectories: true)
        try data.write(to: paths.stateFile, options: .atomic)
    } catch {
        printError(
            "Warning: could not save state to \(paths.stateFile.path): \(error.localizedDescription)"
        )
    }
}

// MARK: - IP Geolocation & VPN Guard

private struct IPApiCoResponse: Decodable {
    let latitude: Double?
    let longitude: Double?
    let timezone: String?
    let utcOffset: String?
    let city: String?
    let countryName: String?

    enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case timezone
        case utcOffset = "utc_offset"
        case city
        case countryName = "country_name"
    }
}

private struct IPWhoIsTimezone: Decodable {
    let id: String?
    let offset: Int?
    let utc: String?
}

private struct IPWhoIsResponse: Decodable {
    let success: Bool?
    let latitude: Double?
    let longitude: Double?
    let city: String?
    let country: String?
    let timezone: IPWhoIsTimezone?
}

private func buildLocationName(city: String?, country: String?) -> String? {
    let c1 = city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let c2 = country?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !c1.isEmpty && !c2.isEmpty { return "\(c1), \(c2)" }
    if !c1.isEmpty { return c1 }
    if !c2.isEmpty { return c2 }
    return nil
}

private func fetchDataSynchronously(from url: URL, timeout: TimeInterval) -> Data? {
    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.timeoutIntervalForRequest = timeout
    sessionConfig.timeoutIntervalForResource = timeout
    sessionConfig.waitsForConnectivity = false
    sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData

    let session = URLSession(configuration: sessionConfig)
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.setValue("sun-darkmode/\(appVersion)", forHTTPHeaderField: "User-Agent")

    let resultBox = LockedBox<Data?>(nil)
    let semaphore = DispatchSemaphore(value: 0)

    let task = session.dataTask(with: request) { data, response, error in
        defer { semaphore.signal() }
        guard error == nil,
            let http = response as? HTTPURLResponse,
            (200...299).contains(http.statusCode),
            let data
        else {
            return
        }
        resultBox.set(data)
    }
    task.resume()

    let waitResult = semaphore.wait(timeout: .now() + timeout)
    if waitResult == .timedOut {
        session.invalidateAndCancel()
        return nil
    }
    session.finishTasksAndInvalidate()
    return resultBox.get()
}

private func matchesLocalTimeZone(
    _ location: IPLocation,
    now: Date,
    localTimeZone: TimeZone = .current
) -> Bool {
    let localOffset = localTimeZone.secondsFromGMT(for: now)
    if let ipOffset = location.utcOffsetSeconds {
        return abs(ipOffset - localOffset) <= maxVPNTimeZoneDiffSeconds
    }
    let expectedLon = (Double(localOffset) / 3600.0) * 15.0
    var diff = (location.coordinates.longitude - expectedLon).truncatingRemainder(dividingBy: 360.0)
    if diff > 180.0 { diff -= 360.0 }
    if diff < -180.0 { diff += 360.0 }
    return abs(diff) <= 45.0
}

private func evaluateIPLocation(
    _ location: IPLocation,
    now: Date,
    localTimeZone: TimeZone = .current
) -> IPLookupOutcome {
    if matchesLocalTimeZone(location, now: now, localTimeZone: localTimeZone) {
        return .success(location.coordinates, location.locationName)
    }
    return .vpnSkipped
}

private func parseIPWhoIsResponse(_ data: Data, now: Date) -> IPLocation? {
    guard let decoded = try? JSONDecoder().decode(IPWhoIsResponse.self, from: data),
        decoded.success == true,
        let lat = decoded.latitude,
        let lon = decoded.longitude,
        isValidLatitude(lat),
        isValidLongitude(lon),
        !(lat == 0 && lon == 0)
    else {
        return nil
    }
    let tzOffset =
        decoded.timezone?.offset
        ?? decoded.timezone?.id.flatMap { TimeZone(identifier: $0)?.secondsFromGMT(for: now) }
        ?? parseUTCOffsetString(decoded.timezone?.utc)
    return IPLocation(
        coordinates: Coordinates(latitude: lat, longitude: lon),
        utcOffsetSeconds: tzOffset,
        locationName: buildLocationName(city: decoded.city, country: decoded.country)
    )
}

private func fetchIPLocationRaw(now: Date) -> IPLocation? {
    if let primaryURL = URL(string: "https://ipapi.co/json/"),
        let data = fetchDataSynchronously(from: primaryURL, timeout: ipTimeoutSeconds),
        let decoded = try? JSONDecoder().decode(IPApiCoResponse.self, from: data),
        let lat = decoded.latitude,
        let lon = decoded.longitude,
        isValidLatitude(lat),
        isValidLongitude(lon),
        !(lat == 0 && lon == 0)
    {
        let tzOffset =
            decoded.timezone.flatMap { TimeZone(identifier: $0)?.secondsFromGMT(for: now) }
            ?? parseUTCOffsetString(decoded.utcOffset)
        return IPLocation(
            coordinates: Coordinates(latitude: lat, longitude: lon),
            utcOffsetSeconds: tzOffset,
            locationName: buildLocationName(city: decoded.city, country: decoded.countryName)
        )
    }

    if let fallbackURL = URL(string: "https://ipwho.is/"),
        let data = fetchDataSynchronously(from: fallbackURL, timeout: ipTimeoutSeconds),
        let location = parseIPWhoIsResponse(data, now: now)
    {
        return location
    }

    return nil
}

private func fetchCoordinatesViaIP(
    now: Date,
    localTimeZone: TimeZone = .current
) -> IPLookupOutcome {
    guard let location = fetchIPLocationRaw(now: now) else {
        return .failed
    }
    return evaluateIPLocation(location, now: now, localTimeZone: localTimeZone)
}

private func isIPLookupDue(
    config: Config,
    state: State,
    now: Date,
    localTimeZone: TimeZone = .current
) -> Bool {
    guard config.autoLocateViaIP else { return false }
    guard let lastChecked = parseISO8601(state.ipCheckedAt) else { return true }
    let elapsed = now.timeIntervalSince(lastChecked)
    if elapsed < 0 { return true }

    let status = state.ipLastStatus ?? (state.ipUpdatedAt != nil ? "ok" : "failed")
    let tzChanged = (state.timeZone != nil && state.timeZone != localTimeZone.identifier)

    switch status {
    case "ok":
        return tzChanged || elapsed >= ipSuccessRetryIntervalSeconds
    case "vpn_skipped":
        return elapsed >= ipVPNSkipRetryIntervalSeconds
    default:
        return elapsed >= ipFailureRetryIntervalSeconds
    }
}

private func estimateCoordinatesFromTimeZone(
    now: Date,
    timeZone: TimeZone = .current
) -> Coordinates {
    let offsetHours = Double(timeZone.secondsFromGMT(for: now)) / 3600.0
    let lon = min(max(offsetHours * 15.0, -180.0), 180.0)
    return Coordinates(latitude: 0.0, longitude: lon)
}

private func isCachedIPCompatibleWithLocalTimeZone(
    state: State,
    now: Date,
    localTimeZone: TimeZone
) -> Bool {
    guard let savedTZId = state.timeZone,
        let savedTZ = TimeZone(identifier: savedTZId)
    else {
        return true
    }
    let diff = abs(savedTZ.secondsFromGMT(for: now) - localTimeZone.secondsFromGMT(for: now))
    return diff <= maxVPNTimeZoneDiffSeconds
}

private func resolveLocation(
    config: Config,
    state: State,
    now: Date,
    localTimeZone: TimeZone = .current
) -> (Coordinates, LocationSource) {
    if config.autoLocateViaIP,
        let lat = state.ipLatitude,
        let lon = state.ipLongitude,
        isValidLatitude(lat),
        isValidLongitude(lon),
        isCachedIPCompatibleWithLocalTimeZone(state: state, now: now, localTimeZone: localTimeZone)
    {
        return (Coordinates(latitude: lat, longitude: lon), .ipCache)
    }
    if let configured = config.explicitCoordinates {
        return (configured, .config)
    }
    return (estimateCoordinatesFromTimeZone(now: now, timeZone: localTimeZone), .timezoneEstimate)
}

// MARK: - NOAA Solar Calculation (100% Offline)

private func degToRad(_ deg: Double) -> Double { deg * .pi / 180.0 }
private func radToDeg(_ rad: Double) -> Double { rad * 180.0 / .pi }

private func normalizeDegrees(_ deg: Double) -> Double {
    let mod = deg.truncatingRemainder(dividingBy: 360.0)
    return mod < 0 ? mod + 360.0 : mod
}

private struct SolarEphemeris {
    let equationOfTimeMinutes: Double
    let declinationRad: Double
}

private func computeEphemeris(for date: Date) -> SolarEphemeris {
    let julianDay = date.timeIntervalSince1970 / 86_400.0 + 2_440_587.5
    let jc = (julianDay - 2_451_545.0) / 36_525.0

    let meanLongDeg = normalizeDegrees(280.46646 + jc * (36_000.76983 + 0.0003032 * jc))
    let meanAnomDeg = 357.52911 + jc * (35_999.05029 - 0.0001537 * jc)
    let eccent = 0.016708634 - jc * (0.000042037 + 0.0000001267 * jc)

    let meanAnomRad = degToRad(meanAnomDeg)
    let eqOfCenter =
        sin(meanAnomRad) * (1.914602 - jc * (0.004817 + 0.000014 * jc))
        + sin(2.0 * meanAnomRad) * (0.019993 - 0.000101 * jc)
        + sin(3.0 * meanAnomRad) * 0.000289

    let trueLongDeg = meanLongDeg + eqOfCenter
    let omegaRad = degToRad(125.04 - 1934.136 * jc)
    let appLongDeg = trueLongDeg - 0.00569 - 0.00478 * sin(omegaRad)

    let meanObliqDeg =
        23.0 + (26.0 + ((21.448 - jc * (46.815 + jc * (0.00059 - jc * 0.001813))) / 60.0)) / 60.0
    let obliqCorrDeg = meanObliqDeg + 0.00256 * cos(omegaRad)

    let obliqCorrRad = degToRad(obliqCorrDeg)
    let appLongRad = degToRad(appLongDeg)
    let declinationRad = asin(sin(obliqCorrRad) * sin(appLongRad))

    let halfObliqTan = tan(obliqCorrRad / 2.0)
    let varY = halfObliqTan * halfObliqTan
    let meanLongRad = degToRad(meanLongDeg)

    let eqOfTimeRad =
        varY * sin(2.0 * meanLongRad)
        - 2.0 * eccent * sin(meanAnomRad)
        + 4.0 * eccent * varY * sin(meanAnomRad) * cos(2.0 * meanLongRad)
        - 0.5 * varY * varY * sin(4.0 * meanLongRad)
        - 1.25 * eccent * eccent * sin(2.0 * meanAnomRad)

    return SolarEphemeris(
        equationOfTimeMinutes: 4.0 * radToDeg(eqOfTimeRad),
        declinationRad: declinationRad
    )
}

private enum HourAngleResult {
    case angleDeg(Double)
    case polarDay
    case polarNight
}

private func hourAngle(latitudeDeg: Double, declinationRad: Double) -> HourAngleResult {
    // Clamp slightly inside poles to prevent division by zero in cos(lat).
    let clampedLat = min(max(latitudeDeg, -89.999), 89.999)
    let latRad = degToRad(clampedLat)
    // Official NOAA sunrise/sunset zenith (accounts for refraction + solar disc radius).
    let zenithRad = degToRad(90.833)
    let cosHA = (cos(zenithRad) / (cos(latRad) * cos(declinationRad)))
        - tan(latRad) * tan(declinationRad)
    if cosHA > 1.0 { return .polarNight }
    if cosHA < -1.0 { return .polarDay }
    return .angleDeg(radToDeg(acos(cosHA)))
}

private func calculateSolarDay(
    for now: Date,
    coords: Coordinates,
    sunriseOffsetMinutes: Int,
    sunsetOffsetMinutes: Int,
    timeZone: TimeZone = .current
) -> SolarDay {
    var localCal = Calendar(identifier: .gregorian)
    localCal.timeZone = timeZone
    let ymd = localCal.dateComponents([.year, .month, .day], from: now)

    var utcCal = Calendar(identifier: .gregorian)
    utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? timeZone
    let utcMidnight =
        utcCal.date(from: DateComponents(year: ymd.year, month: ymd.month, day: ymd.day)) ?? now

    // Approximate solar noon in UTC on the local calendar date.
    let approxNoonUTC = utcMidnight.addingTimeInterval((720.0 - 4.0 * coords.longitude) * 60.0)
    let initial = computeEphemeris(for: approxNoonUTC)

    let initialHA = hourAngle(latitudeDeg: coords.latitude, declinationRad: initial.declinationRad)
    guard case .angleDeg(let haDeg) = initialHA else {
        return {
            if case .polarDay = initialHA { return .polarDay }
            return .polarNight
        }()
    }

    let noonMin = 720.0 - 4.0 * coords.longitude - initial.equationOfTimeMinutes
    let riseGuess = utcMidnight.addingTimeInterval((noonMin - 4.0 * haDeg) * 60.0)
    let setGuess = utcMidnight.addingTimeInterval((noonMin + 4.0 * haDeg) * 60.0)

    // Second pass at each event instant for sub-minute accuracy.
    let riseEph = computeEphemeris(for: riseGuess)
    let setEph = computeEphemeris(for: setGuess)

    let riseUTCMin: Double
    if case .angleDeg(let riseHA) = hourAngle(
        latitudeDeg: coords.latitude, declinationRad: riseEph.declinationRad)
    {
        riseUTCMin = 720.0 - 4.0 * (coords.longitude + riseHA) - riseEph.equationOfTimeMinutes
    } else {
        riseUTCMin = noonMin - 4.0 * haDeg
    }

    let setUTCMin: Double
    if case .angleDeg(let setHA) = hourAngle(
        latitudeDeg: coords.latitude, declinationRad: setEph.declinationRad)
    {
        setUTCMin = 720.0 - 4.0 * (coords.longitude - setHA) - setEph.equationOfTimeMinutes
    } else {
        setUTCMin = noonMin + 4.0 * haDeg
    }

    let sunrise = utcMidnight.addingTimeInterval(
        (riseUTCMin + Double(sunriseOffsetMinutes)) * 60.0)
    let sunset = utcMidnight.addingTimeInterval(
        (setUTCMin + Double(sunsetOffsetMinutes)) * 60.0)
    return .normal(sunrise: sunrise, sunset: sunset)
}

private struct SolarEvent {
    let date: Date
    let targetDark: Bool
    let cycleDate: String
}

private func solarSchedule(
    for now: Date,
    coords: Coordinates,
    sunriseOffsetMinutes: Int,
    sunsetOffsetMinutes: Int,
    timeZone: TimeZone = .current
) -> (current: SolarCycle, next: SolarEvent?) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let start = calendar.startOfDay(for: now)
    var today = SolarDay.polarNight
    var events: [SolarEvent] = []

    // Evaluate across -2...2 days so offsets pushing sunrise or sunset past midnight work cleanly.
    for delta in -2...2 {
        guard let day = calendar.date(byAdding: .day, value: delta, to: start) else { continue }
        let solar = calculateSolarDay(
            for: day,
            coords: coords,
            sunriseOffsetMinutes: sunriseOffsetMinutes,
            sunsetOffsetMinutes: sunsetOffsetMinutes,
            timeZone: timeZone
        )
        if delta == 0 { today = solar }
        let key = formatCycleDate(day, calendar: calendar)
        switch solar {
        case .normal(let rise, let set):
            events.append(SolarEvent(date: rise, targetDark: false, cycleDate: key))
            events.append(SolarEvent(date: set, targetDark: true, cycleDate: key))
        case .polarDay:
            events.append(SolarEvent(date: day, targetDark: false, cycleDate: "polar"))
        case .polarNight:
            events.append(SolarEvent(date: day, targetDark: true, cycleDate: "polar"))
        }
    }

    events.sort { $0.date < $1.date }
    let last = events.last { $0.date <= now }
    let current = SolarCycle(
        period: last?.targetDark == false ? "day" : "night",
        cycleDate: last?.cycleDate ?? formatCycleDate(start, calendar: calendar),
        day: today
    )
    let next = events.first { $0.date > now && $0.targetDark != current.shouldBeDark }
    return (current, next)
}

private func needsTransition(state: State, current: SolarCycle) -> Bool {
    guard let lastPeriod = state.period else { return true }
    if lastPeriod != current.period { return true }
    if let lastCycleDate = state.cycleDate, lastCycleDate != current.cycleDate {
        return true
    }
    return false
}

private func formatCountdown(seconds: TimeInterval) -> String {
    let totalSeconds = max(0, Int(seconds.rounded()))
    if totalSeconds < 60 { return "in <1m" }
    let totalMinutes = totalSeconds / 60
    let hours = totalMinutes / 60
    let mins = totalMinutes % 60
    if hours == 0 { return "in \(mins)m" }
    if mins == 0 { return "in \(hours)h" }
    return "in \(hours)h \(mins)m"
}

private struct ScheduleHealth {
    let active: Bool
    let summary: String
}

private func checkScheduleHealth(paths: Paths) -> ScheduleHealth {
    let uid = getuid()
    let target = "gui/\(uid)/\(serviceLabel)"
    let res = runProcess(executable: "/bin/launchctl", arguments: ["print", target])
    if res.status == 0 {
        return ScheduleHealth(active: true, summary: "every 5 min + on wake")
    }
    if FileManager.default.fileExists(atPath: paths.plistFile.path) {
        return ScheduleHealth(active: false, summary: "not loaded (check Login Items or re-run install.sh)")
    }
    return ScheduleHealth(active: false, summary: "not installed (run install.sh)")
}

// MARK: - macOS Appearance (SkyLight Direct + osascript Fallback)

private typealias SLSGetBoolFn = @convention(c) () -> Bool
private typealias SLSSetBoolFn = @convention(c) (Bool) -> Void

private func withSkyLight<T>(_ body: (UnsafeMutableRawPointer) -> T) -> T? {
    guard let handle = dlopen(skyLightPath, RTLD_LAZY) else { return nil }
    defer { dlclose(handle) }
    return body(handle)
}

private func runProcess(
    executable: String,
    arguments: [String]
) -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments

    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe

    do {
        try process.run()
    } catch {
        return (-1, "", error.localizedDescription)
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let outStr =
        String(data: outData, encoding: .utf8)?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
    let errStr =
        String(data: errData, encoding: .utf8)?.trimmingCharacters(
            in: .whitespacesAndNewlines) ?? ""
    return (process.terminationStatus, outStr, errStr)
}

private func isAutoAppearanceEnabled() -> Bool? {
    if let enabled: Bool = withSkyLight({ handle -> Bool? in
        guard let sym = dlsym(handle, "SLSGetAppearanceThemeSwitchesAutomatically") else {
            return nil
        }
        let fn = unsafeBitCast(sym, to: SLSGetBoolFn.self)
        return fn()
    }) ?? nil {
        return enabled
    }
    if let val = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[
        "AppleInterfaceStyleSwitchesAutomatically"] as? Bool
    {
        return val
    }
    return nil
}

private func readDarkMode() -> Bool? {
    if let isDark: Bool = withSkyLight({ handle -> Bool? in
        guard let sym = dlsym(handle, "SLSGetAppearanceThemeLegacy") else { return nil }
        let fn = unsafeBitCast(sym, to: SLSGetBoolFn.self)
        return fn()
    }) ?? nil {
        return isDark
    }

    let res = runProcess(
        executable: "/usr/bin/osascript",
        arguments: [
            "-e", "tell application \"System Events\" to tell appearance preferences to get dark mode",
        ]
    )
    if res.status == 0 {
        if res.stdout == "true" { return true }
        if res.stdout == "false" { return false }
    }

    let style =
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[
            "AppleInterfaceStyle"] as? String
    return style == "Dark"
}

private func setDarkMode(_ dark: Bool) -> Bool {
    let appliedViaSkyLight: Bool = withSkyLight { handle in
        guard let setDarkSym = dlsym(handle, "SLSSetAppearanceThemeLegacy") else {
            return false
        }
        if let setAutoSym = dlsym(handle, "SLSSetAppearanceThemeSwitchesAutomatically") {
            let setAuto = unsafeBitCast(setAutoSym, to: SLSSetBoolFn.self)
            setAuto(false)
        }
        let setDark = unsafeBitCast(setDarkSym, to: SLSSetBoolFn.self)
        setDark(dark)
        return true
    } ?? false

    if appliedViaSkyLight {
        return true
    }

    let flag = dark ? "true" : "false"
    let res = runProcess(
        executable: "/usr/bin/osascript",
        arguments: [
            "-e",
            "tell application \"System Events\" to tell appearance preferences to set dark mode to \(flag)",
        ]
    )
    if res.status != 0 {
        let detail = res.stderr.isEmpty ? "exit status \(res.status)" : res.stderr
        printError("Failed to toggle Dark Mode via osascript: \(detail)")
        return false
    }
    return true
}

// MARK: - Formatting & Output

private func printSolarSummary(
    paths: Paths,
    coords: Coordinates,
    source: LocationSource,
    config: Config,
    state: State,
    cycle: SolarCycle,
    next: SolarEvent?,
    now: Date
) {
    print("Config file:   \(paths.configFile.path)")
    if source == .ipCache, let locName = state.ipLocationName, !locName.isEmpty {
        print("Location:      \(locName) (\(formatCoords(coords)), \(source.rawValue))")
    } else {
        print("Coordinates:   \(formatCoords(coords)) (\(source.rawValue))")
    }
    if source == .ipCache, let fallback = config.explicitCoordinates {
        print("Config backup: \(formatCoords(fallback)) (config.json)")
    }
    if config.autoLocateViaIP {
        if let checkedDate = parseISO8601(state.ipCheckedAt) {
            let suffix: String
            switch state.ipLastStatus {
            case "vpn_skipped":
                suffix = " - skipped: IP timezone mismatch (VPN?), retries in 1h"
            case "failed":
                suffix = " - failed, retries in 15m"
            default:
                suffix = ""
            }
            print("IP auto-check: enabled (last checked \(formatLocalDateTime(checkedDate))\(suffix))")
        } else {
            print("IP auto-check: enabled (not yet checked)")
        }
    } else {
        print("IP auto-check: disabled")
    }

    switch cycle.day {
    case .normal(let sunrise, let sunset):
        print(
            "Sunrise:       \(formatLocalTime(sunrise))\(formatOffsetNote(config.sunriseOffsetMinutes))"
        )
        print(
            "Sunset:        \(formatLocalTime(sunset))\(formatOffsetNote(config.sunsetOffsetMinutes))"
        )
    case .polarDay:
        print("Sunrise:       none (sun stays above horizon)")
        print("Sunset:        none (sun stays above horizon)")
    case .polarNight:
        print("Sunrise:       none (sun stays below horizon)")
        print("Sunset:        none (sun stays below horizon)")
    }

    if let next {
        let modeName = next.targetDark ? "Dark Mode" : "Light Mode"
        let countdown = formatCountdown(seconds: next.date.timeIntervalSince(now))
        print("Next switch:   \(modeName) \(countdown) (at \(formatShortLocalTime(next.date)))")
    }

    print("Current time:  \(formatLocalDateTime(now))")
    print("Solar period:  \(cycle.period) (cycle \(cycle.cycleDate))")

    if let lastPeriod = state.period {
        let cyclePart = state.cycleDate.map { "cycle \($0)" } ?? "no cycle date"
        let timePart: String
        if let updated = parseISO8601(state.updatedAt) {
            timePart = ", \(formatLocalDateTime(updated))"
        } else {
            timePart = ""
        }
        print("Last applied:  \(lastPeriod) (\(cyclePart)\(timePart))")
    } else {
        print("Last applied:  none (not yet run)")
    }
}

private func printUsage() {
    let text = """
        sun-darkmode \(appVersion) - switch macOS Dark Mode at local sunrise and sunset

        Usage:
          sun-darkmode              Open interactive menu in Terminal (silent check in background)
          sun-darkmode --menu       Open interactive settings menu (click or arrow keys)
          sun-darkmode --run        Run solar check once without opening the menu
          sun-darkmode --status     Show location, sunrise/sunset, next switch, and current state
          sun-darkmode --dry-run    Show what action would be taken without making changes
          sun-darkmode --force      Force macOS appearance to match the current solar period
          sun-darkmode --uninstall  Unload schedule and remove all installed files
          sun-darkmode --version    Show version number
          sun-darkmode --help       Show this help message
        """
    print(text)
}

// MARK: - Interactive Terminal Menu

private let menuOffsetStepMinutes = 5
private let menuOffsetMinMinutes = -180
private let menuOffsetMaxMinutes = 180

private enum MenuKeyEvent: Equatable {
    case up
    case down
    case left
    case right
    case increment
    case decrement
    case reset
    case activate
    case escape
    case quit
    case click(row: Int, col: Int)
    case none
}

private func parseSGRMouseSequence(_ seq: String) -> MenuKeyEvent {
    guard let lastChar = seq.last, lastChar == "M" || lastChar == "m" else {
        return .none
    }
    // Only act on button press ('M'), ignore release ('m').
    guard lastChar == "M" else { return .none }
    let parts = seq.dropLast().split(separator: ";")
    guard parts.count == 3,
        let button = Int(parts[0]),
        let col = Int(parts[1]),
        let row = Int(parts[2])
    else {
        return .none
    }
    // Scroll wheel up/down
    if button == 64 { return .up }
    if button == 65 { return .down }
    // Left click press (low 2 bits == 0, not motion bit 32, not scroll bit 64)
    if (button & 0b11) == 0 && (button & 32) == 0 && (button & 64) == 0 {
        return .click(row: row, col: col)
    }
    return .none
}

private func readByteFromStdin(timeoutMs: Int32? = nil) -> UInt8? {
    if let timeoutMs {
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pfd, 1, timeoutMs)
        guard ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 else { return nil }
    }
    var byte: UInt8 = 0
    let count = Darwin.read(STDIN_FILENO, &byte, 1)
    return count == 1 ? byte : nil
}

private func readMenuKeyEvent() -> MenuKeyEvent {
    guard let first = readByteFromStdin() else { return .quit }
    switch first {
    case 0x03, UInt8(ascii: "q"), UInt8(ascii: "Q"):
        return .quit
    case 0x0D, 0x0A, UInt8(ascii: " "):
        return .activate
    case UInt8(ascii: "+"), UInt8(ascii: "="):
        return .increment
    case UInt8(ascii: "-"), UInt8(ascii: "_"):
        return .decrement
    case UInt8(ascii: "0"), UInt8(ascii: "r"), UInt8(ascii: "R"):
        return .reset
    case UInt8(ascii: "k"), UInt8(ascii: "K"):
        return .up
    case UInt8(ascii: "j"), UInt8(ascii: "J"):
        return .down
    case UInt8(ascii: "h"), UInt8(ascii: "H"):
        return .left
    case UInt8(ascii: "l"), UInt8(ascii: "L"):
        return .right
    case 0x1B:
        guard let second = readByteFromStdin(timeoutMs: 25) else { return .escape }
        guard second == UInt8(ascii: "[") else { return .none }
        guard let third = readByteFromStdin(timeoutMs: 25) else { return .none }
        switch third {
        case UInt8(ascii: "A"): return .up
        case UInt8(ascii: "B"): return .down
        case UInt8(ascii: "C"): return .right
        case UInt8(ascii: "D"): return .left
        case UInt8(ascii: "<"):
            var seq = ""
            for _ in 0..<32 {
                guard let ch = readByteFromStdin(timeoutMs: 25) else { break }
                let scalar = UnicodeScalar(ch)
                seq.append(Character(scalar))
                if ch == UInt8(ascii: "M") || ch == UInt8(ascii: "m") {
                    break
                }
            }
            return parseSGRMouseSequence(seq)
        default:
            return .none
        }
    default:
        return .none
    }
}

private func writeStdout(_ text: String) {
    let bytes = Array(text.utf8)
    bytes.withUnsafeBytes { ptr in
        guard let base = ptr.baseAddress else { return }
        _ = Darwin.write(STDOUT_FILENO, base, ptr.count)
    }
}

private func formatShortLocalTime(_ date: Date, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "h:mm a"
    return formatter.string(from: date)
}

private func formatCenteredOffset(_ minutes: Int) -> String {
    let text: String
    if minutes > 0 {
        text = "+\(minutes)m"
    } else {
        text = "\(minutes)m"
    }
    let width = 8
    if text.count >= width { return text }
    let padLeft = (width - text.count) / 2
    let padRight = width - text.count - padLeft
    return String(repeating: " ", count: padLeft) + text + String(repeating: " ", count: padRight)
}

private func formatShortCoords(_ coords: Coordinates) -> String {
    String(format: "%.2f, %.2f", coords.latitude, coords.longitude)
}

private func renderMenu(
    config: Config,
    state: State,
    schedule: ScheduleHealth,
    selected: Int,
    statusMessage: String,
    statusIsWarning: Bool,
    confirmUninstall: Bool
) {
    let now = Date()
    let localTZ = TimeZone.current
    let (coords, source) = resolveLocation(
        config: config, state: state, now: now, localTimeZone: localTZ)
    let baseDay = calculateSolarDay(
        for: now, coords: coords, sunriseOffsetMinutes: 0, sunsetOffsetMinutes: 0, timeZone: localTZ
    )
    let (cycle, next) = solarSchedule(
        for: now,
        coords: coords,
        sunriseOffsetMinutes: config.sunriseOffsetMinutes,
        sunsetOffsetMinutes: config.sunsetOffsetMinutes,
        timeZone: localTZ
    )
    let darkLabel: String
    if let isDark = readDarkMode() {
        darkLabel = isDark ? "Dark Mode" : "Light Mode"
    } else {
        darkLabel = "Unknown"
    }

    let locationLine: String
    if source == .ipCache, let locName = state.ipLocationName, !locName.isEmpty {
        locationLine = "\(locName) \u{1B}[2m(\(formatShortCoords(coords)))\u{1B}[0m"
    } else {
        locationLine = "\(formatCoords(coords)) \u{1B}[2m(\(source.rawValue))\u{1B}[0m"
    }

    let sunriseLine: String
    let sunsetLine: String
    switch (baseDay, cycle.day) {
    case (.normal(let baseRise, let baseSet), .normal(let adjRise, let adjSet)):
        let baseRiseStr = formatShortLocalTime(baseRise, timeZone: localTZ)
        let adjRiseStr = formatShortLocalTime(adjRise, timeZone: localTZ)
        let baseSetStr = formatShortLocalTime(baseSet, timeZone: localTZ)
        let adjSetStr = formatShortLocalTime(adjSet, timeZone: localTZ)
        if config.sunriseOffsetMinutes == 0 {
            sunriseLine = "\(baseRiseStr)  \u{1B}[2m(no offset)\u{1B}[0m"
        } else {
            let sign = config.sunriseOffsetMinutes > 0 ? "+" : ""
            sunriseLine =
                "\(baseRiseStr)  ->  \u{1B}[1m\(adjRiseStr)\u{1B}[0m  \u{1B}[2m(\(sign)\(config.sunriseOffsetMinutes) min)\u{1B}[0m"
        }
        if config.sunsetOffsetMinutes == 0 {
            sunsetLine = "\(baseSetStr)  \u{1B}[2m(no offset)\u{1B}[0m"
        } else {
            let sign = config.sunsetOffsetMinutes > 0 ? "+" : ""
            sunsetLine =
                "\(baseSetStr)  ->  \u{1B}[1m\(adjSetStr)\u{1B}[0m  \u{1B}[2m(\(sign)\(config.sunsetOffsetMinutes) min)\u{1B}[0m"
        }
    case (.polarDay, _):
        sunriseLine = "none (sun stays above horizon)"
        sunsetLine = "none (sun stays above horizon)"
    default:
        sunriseLine = "none (sun stays below horizon)"
        sunsetLine = "none (sun stays below horizon)"
    }

    let nextLine: String
    if let next {
        let nextMode = next.targetDark ? "Dark Mode" : "Light Mode"
        let countdown = formatCountdown(seconds: next.date.timeIntervalSince(now))
        nextLine =
            "\u{1B}[1m\(nextMode)\u{1B}[0m \(countdown) \u{1B}[2m(at \(formatShortLocalTime(next.date, timeZone: localTZ)))\u{1B}[0m"
    } else {
        nextLine = "\u{1B}[2mnone today (polar cycle)\u{1B}[0m"
    }

    let scheduleLine =
        schedule.active
        ? "\u{1B}[32mActive\u{1B}[0m \u{1B}[2m(\(schedule.summary))\u{1B}[0m"
        : "\u{1B}[33mNot active\u{1B}[0m \u{1B}[2m(\(schedule.summary))\u{1B}[0m"

    func rowPrefix(_ idx: Int) -> String {
        selected == idx ? "  \u{1B}[1;36m>\u{1B}[0m " : "    "
    }

    func rowLabel(_ text: String, _ idx: Int) -> String {
        let padded = text.padding(toLength: 18, withPad: " ", startingAt: 0)
        return selected == idx ? "\u{1B}[1m\(padded)\u{1B}[0m" : padded
    }

    func button(_ label: String, highlighted: Bool, dim: Bool = false) -> String {
        if highlighted {
            return "\u{1B}[1;36m\(label)\u{1B}[0m"
        }
        if dim {
            return "\u{1B}[2m\(label)\u{1B}[0m"
        }
        return "\u{1B}[37m\(label)\u{1B}[0m"
    }

    let riseResetBtn =
        config.sunriseOffsetMinutes != 0
        ? "  \(button("[ 0 ]", highlighted: selected == 0, dim: true))" : ""
    let setResetBtn =
        config.sunsetOffsetMinutes != 0
        ? "  \(button("[ 0 ]", highlighted: selected == 1, dim: true))" : ""
    let autoBtn =
        config.autoLocateViaIP
        ? "\u{1B}[1;32m[ ON  ]\u{1B}[0m"
        : "\u{1B}[2m[ OFF ]\u{1B}[0m"
    let refreshHint =
        config.autoLocateViaIP
        ? "\u{1B}[2mUpdate city via IP right now\u{1B}[0m"
        : "\u{1B}[2mTurn Auto-locate ON to refresh via IP\u{1B}[0m"
    let targetModeName = cycle.shouldBeDark ? "Dark Mode" : "Light Mode"
    let uninstallText =
        confirmUninstall
        ? "\u{1B}[1;31m[ Confirm Uninstall ]\u{1B}[0m"
        : "\u{1B}[2mRemove sun-darkmode completely\u{1B}[0m"

    let feedbackLine: String
    if statusMessage.isEmpty {
        feedbackLine = ""
    } else if statusIsWarning {
        feedbackLine = "  \u{1B}[33m\(statusMessage)\u{1B}[0m"
    } else {
        feedbackLine = "  \u{1B}[32m\(statusMessage)\u{1B}[0m"
    }

    // Exact 1-indexed line layout:
    // Menu items sit on rows 11..17; offset buttons on cols 23..27 ([ - ]), 38..42 ([ + ]), 45..49 ([ 0 ]).
    let lines: [String] = [
        "",
        "  \u{1B}[1;36msun-darkmode\u{1B}[0m \u{1B}[2mv\(appVersion)\u{1B}[0m",
        "  \u{1B}[2m--------------------------------------------------------\u{1B}[0m",
        "  \u{1B}[2mLocation\u{1B}[0m   \(locationLine)",
        "  \u{1B}[2mSunrise\u{1B}[0m    \(sunriseLine)",
        "  \u{1B}[2mSunset\u{1B}[0m     \(sunsetLine)",
        "  \u{1B}[2mNext\u{1B}[0m       \(nextLine)",
        "  \u{1B}[2mMac now\u{1B}[0m    \(darkLabel) \u{1B}[2m(solar period: \(cycle.period))\u{1B}[0m",
        "  \u{1B}[2mSchedule\u{1B}[0m   \(scheduleLine)",
        "",
        "\(rowPrefix(0))\(rowLabel("Sunrise offset", 0))\(button("[ - ]", highlighted: selected == 0)) \(formatCenteredOffset(config.sunriseOffsetMinutes)) \(button("[ + ]", highlighted: selected == 0))\(riseResetBtn)",
        "\(rowPrefix(1))\(rowLabel("Sunset offset", 1))\(button("[ - ]", highlighted: selected == 1)) \(formatCenteredOffset(config.sunsetOffsetMinutes)) \(button("[ + ]", highlighted: selected == 1))\(setResetBtn)",
        "\(rowPrefix(2))\(rowLabel("Auto-locate (IP)", 2))\(autoBtn)",
        "\(rowPrefix(3))\(rowLabel("Refresh location", 3))\(refreshHint)",
        "\(rowPrefix(4))\(rowLabel("Sync Mac now", 4))\u{1B}[2mApply \(targetModeName) right now\u{1B}[0m",
        "\(rowPrefix(5))\(rowLabel("Uninstall", 5))\(uninstallText)",
        "\(rowPrefix(6))\(rowLabel("Done", 6))\u{1B}[2mExit menu (changes auto-save)\u{1B}[0m",
        "",
        feedbackLine,
        "  \u{1B}[2mClick buttons or use arrows + Enter (0 resets offset, q quits)\u{1B}[0m",
    ]

    writeStdout("\u{1B}[2J\u{1B}[H" + lines.joined(separator: "\r\n") + "\r\n")
}

private func runInteractiveMenu(paths: Paths) -> Int32 {
    guard isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 else {
        printError("--menu requires an interactive terminal.")
        return 1
    }

    var origTermios = termios()
    guard tcgetattr(STDIN_FILENO, &origTermios) == 0 else {
        printError("Could not read terminal settings.")
        return 1
    }

    var raw = origTermios
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
    raw.c_cc.16 = 1  // VMIN
    raw.c_cc.17 = 0  // VTIME
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
        printError("Could not enter interactive terminal mode.")
        return 1
    }

    // Enter alternate screen, hide cursor, enable SGR mouse press reporting.
    writeStdout("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1000h\u{1B}[?1006h")

    var shouldRunUninstallAfterExit = false

    do {
        defer {
            writeStdout("\u{1B}[?1006l\u{1B}[?1000l\u{1B}[?25h\u{1B}[?1049l")
            var restore = origTermios
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &restore)
        }

        var config = loadConfig(from: paths.configFile)
        var state = loadState(from: paths.stateFile)
        let schedule = checkScheduleHealth(paths: paths)
        var selected = 1  // Start on Sunset offset (the most common tweak)
        var statusMessage = ""
        var statusIsWarning = false
        var confirmUninstall = false
        let itemCount = 7

        func setOffset(row: Int, value: Int) {
            confirmUninstall = false
            let clamped = min(max(value, menuOffsetMinMinutes), menuOffsetMaxMinutes)
            if row == 0 {
                config.sunriseOffsetMinutes = clamped
                if saveConfig(config, to: paths) {
                    let sign = clamped > 0 ? "+" : ""
                    statusMessage = "Saved sunrise offset: \(sign)\(clamped) min"
                    statusIsWarning = false
                } else {
                    statusMessage = "Could not save config.json"
                    statusIsWarning = true
                }
            } else if row == 1 {
                config.sunsetOffsetMinutes = clamped
                if saveConfig(config, to: paths) {
                    let sign = clamped > 0 ? "+" : ""
                    statusMessage = "Saved sunset offset: \(sign)\(clamped) min"
                    statusIsWarning = false
                } else {
                    statusMessage = "Could not save config.json"
                    statusIsWarning = true
                }
            }
        }

        func adjustOffset(row: Int, delta: Int) {
            let current = row == 0 ? config.sunriseOffsetMinutes : config.sunsetOffsetMinutes
            setOffset(row: row, value: current + delta)
        }

        func toggleAutoLocate() {
            confirmUninstall = false
            config.autoLocateViaIP.toggle()
            if saveConfig(config, to: paths) {
                statusMessage =
                    config.autoLocateViaIP
                    ? "Saved: IP auto-locate turned ON"
                    : "Saved: IP auto-locate turned OFF (100% offline)"
                statusIsWarning = false
            } else {
                statusMessage = "Could not save config.json"
                statusIsWarning = true
            }
        }

        func refreshLocationNow() {
            confirmUninstall = false
            guard config.autoLocateViaIP else {
                statusMessage = "Auto-locate is OFF. Turn it ON first to refresh via IP."
                statusIsWarning = true
                return
            }
            renderMenu(
                config: config, state: state, schedule: schedule, selected: selected,
                statusMessage: "Checking location via IP...", statusIsWarning: false,
                confirmUninstall: false)
            let lock = lockState(paths, quiet: true)
            guard lock >= 0 else {
                statusMessage = "Could not lock state file."
                statusIsWarning = true
                return
            }
            defer { close(lock) }
            state = loadState(from: paths.stateFile)
            let now = Date()
            let localTZ = TimeZone.current
            state.ipCheckedAt = formatISO8601(now)
            switch fetchCoordinatesViaIP(now: now, localTimeZone: localTZ) {
            case .success(let detected, let name):
                state.ipLatitude = detected.latitude
                state.ipLongitude = detected.longitude
                state.ipLocationName = name
                state.ipUpdatedAt = state.ipCheckedAt
                state.ipLastStatus = "ok"
                state.timeZone = localTZ.identifier
                saveState(state, to: paths)
                let label = name ?? formatCoords(detected)
                statusMessage = "Updated location: \(label)"
                statusIsWarning = false
            case .vpnSkipped:
                state.ipLastStatus = "vpn_skipped"
                saveState(state, to: paths)
                statusMessage = "Skipped: IP timezone didn't match Mac clock (VPN?)."
                statusIsWarning = true
            case .failed:
                state.ipLastStatus = "failed"
                saveState(state, to: paths)
                statusMessage = "Could not reach location service (offline?)."
                statusIsWarning = true
            }
        }

        func syncMacNow() {
            confirmUninstall = false
            let lock = lockState(paths, quiet: true)
            guard lock >= 0 else {
                statusMessage = "Could not lock state file."
                statusIsWarning = true
                return
            }
            defer { close(lock) }
            state = loadState(from: paths.stateFile)
            let now = Date()
            let localTZ = TimeZone.current
            let (coords, _) = resolveLocation(
                config: config, state: state, now: now, localTimeZone: localTZ)
            let cycle = solarSchedule(
                for: now,
                coords: coords,
                sunriseOffsetMinutes: config.sunriseOffsetMinutes,
                sunsetOffsetMinutes: config.sunsetOffsetMinutes,
                timeZone: localTZ
            ).current
            if setDarkMode(cycle.shouldBeDark) {
                state.period = cycle.period
                state.cycleDate = cycle.cycleDate
                state.updatedAt = formatISO8601(now)
                saveState(state, to: paths)
                let modeName = cycle.shouldBeDark ? "Dark Mode" : "Light Mode"
                statusMessage = "Switched macOS to \(modeName) (\(cycle.period))."
                statusIsWarning = false
            } else {
                statusMessage = "Failed to switch macOS appearance."
                statusIsWarning = true
            }
        }

        var running = true
        while running {
            state = loadState(from: paths.stateFile)
            renderMenu(
                config: config,
                state: state,
                schedule: schedule,
                selected: selected,
                statusMessage: statusMessage,
                statusIsWarning: statusIsWarning,
                confirmUninstall: confirmUninstall
            )

            let event = readMenuKeyEvent()
            switch event {
            case .quit:
                running = false
            case .escape:
                if confirmUninstall {
                    confirmUninstall = false
                    statusMessage = "Uninstall cancelled."
                    statusIsWarning = false
                } else {
                    running = false
                }
            case .up:
                confirmUninstall = false
                selected = (selected - 1 + itemCount) % itemCount
            case .down:
                confirmUninstall = false
                selected = (selected + 1) % itemCount
            case .left, .decrement:
                if selected == 0 || selected == 1 {
                    adjustOffset(row: selected, delta: -menuOffsetStepMinutes)
                } else if selected == 2 {
                    toggleAutoLocate()
                }
            case .right, .increment:
                if selected == 0 || selected == 1 {
                    adjustOffset(row: selected, delta: menuOffsetStepMinutes)
                } else if selected == 2 {
                    toggleAutoLocate()
                }
            case .reset:
                if selected == 0 || selected == 1 {
                    setOffset(row: selected, value: 0)
                }
            case .activate:
                switch selected {
                case 0, 1:
                    adjustOffset(row: selected, delta: menuOffsetStepMinutes)
                case 2:
                    toggleAutoLocate()
                case 3:
                    refreshLocationNow()
                case 4:
                    syncMacNow()
                case 5:
                    if confirmUninstall {
                        shouldRunUninstallAfterExit = true
                        running = false
                    } else {
                        confirmUninstall = true
                        statusMessage = "Press Enter or click Uninstall again to confirm removal."
                        statusIsWarning = true
                    }
                case 6:
                    running = false
                default:
                    break
                }
            case .click(let row, let col):
                let menuIdx = row - 11
                guard (0..<itemCount).contains(menuIdx) else { break }
                selected = menuIdx
                switch menuIdx {
                case 0, 1:
                    if (22...28).contains(col) {
                        adjustOffset(row: menuIdx, delta: -menuOffsetStepMinutes)
                    } else if (37...43).contains(col) {
                        adjustOffset(row: menuIdx, delta: menuOffsetStepMinutes)
                    } else if (44...50).contains(col) {
                        let current = menuIdx == 0
                            ? config.sunriseOffsetMinutes : config.sunsetOffsetMinutes
                        if current != 0 {
                            setOffset(row: menuIdx, value: 0)
                        }
                    } else {
                        confirmUninstall = false
                    }
                case 2:
                    toggleAutoLocate()
                case 3:
                    refreshLocationNow()
                case 4:
                    syncMacNow()
                case 5:
                    if confirmUninstall {
                        shouldRunUninstallAfterExit = true
                        running = false
                    } else {
                        confirmUninstall = true
                        statusMessage = "Click Uninstall or press Enter again to confirm removal."
                        statusIsWarning = true
                    }
                case 6:
                    running = false
                default:
                    break
                }
            case .none:
                break
            }
        }
    }

    if shouldRunUninstallAfterExit {
        return runUninstall(paths: paths)
    }
    return 0
}

// MARK: - Commands

private func runUninstall(paths: Paths) -> Int32 {
    let uid = getuid()
    let target = "gui/\(uid)/\(serviceLabel)"
    let unload = runProcess(executable: "/bin/launchctl", arguments: ["bootout", target])
    if unload.status == 0 {
        print("Unloaded background schedule (\(serviceLabel)).")
    }

    let fm = FileManager.default
    let items: [(String, URL)] = [
        ("schedule plist", paths.plistFile),
        ("state directory", paths.stateDir),
        ("config directory", paths.configDir),
        ("binary", paths.binaryFile),
    ]

    var hadError = false
    for (label, url) in items {
        let exists =
            fm.fileExists(atPath: url.path)
            || (try? fm.attributesOfItem(atPath: url.path)) != nil
        if exists {
            do {
                try fm.removeItem(at: url)
                print("Removed \(label): \(url.path)")
            } catch {
                printError("Could not remove \(label) (\(url.path)): \(error.localizedDescription)")
                hadError = true
            }
        }
    }

    if !hadError {
        print("sun-darkmode uninstalled cleanly. Night Shift settings were not touched.")
        print(
            "To return to Apple's automatic appearance schedule, go to System Settings -> Appearance and select Auto."
        )
    }
    return hadError ? 1 : 0
}

private enum Command {
    case defaultAction
    case run
    case menu
    case status
    case dryRun
    case force
    case uninstall
    case version
    case help
}

private func parseCommand(_ args: [String]) -> Command? {
    guard args.count <= 2 else { return nil }
    if args.count == 1 { return .defaultAction }
    switch args[1] {
    case "--run": return .run
    case "--menu", "-m": return .menu
    case "--status": return .status
    case "--dry-run": return .dryRun
    case "--force": return .force
    case "--uninstall": return .uninstall
    case "--version", "-v": return .version
    case "--help", "-h": return .help
    default: return nil
    }
}

// MARK: - Entry Point

private func main() -> Int32 {
    let paths = Paths()
    guard let parsedCommand = parseCommand(CommandLine.arguments) else {
        printError("Unknown arguments. Run 'sun-darkmode --help' for usage.")
        return 2
    }

    let command: Command
    if parsedCommand == .defaultAction {
        if isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 {
            command = .menu
        } else {
            command = .run
        }
    } else {
        command = parsedCommand
    }

    if command == .help {
        printUsage()
        return 0
    }

    if command == .version {
        print("sun-darkmode \(appVersion)")
        return 0
    }

    if command == .uninstall {
        return runUninstall(paths: paths)
    }

    if command == .menu {
        return runInteractiveMenu(paths: paths)
    }

    let isReadOnly = (command == .status || command == .dryRun)
    var lock: Int32 = -1
    if !isReadOnly {
        lock = lockState(paths)
        guard lock >= 0 else { return 1 }
    }
    defer { if lock >= 0 { close(lock) } }

    var now = Date()
    let localTZ = TimeZone.current
    let config = loadConfig(from: paths.configFile)
    var state = loadState(from: paths.stateFile)

    var stateDirty = false

    if !isReadOnly && isIPLookupDue(config: config, state: state, now: now, localTimeZone: localTZ)
    {
        state.ipCheckedAt = formatISO8601(now)
        stateDirty = true
        switch fetchCoordinatesViaIP(now: now, localTimeZone: localTZ) {
        case .success(let detected, let name):
            state.ipLatitude = detected.latitude
            state.ipLongitude = detected.longitude
            state.ipLocationName = name
            state.ipUpdatedAt = state.ipCheckedAt
            state.ipLastStatus = "ok"
            state.timeZone = localTZ.identifier
        case .vpnSkipped:
            state.ipLastStatus = "vpn_skipped"
        case .failed:
            state.ipLastStatus = "failed"
        }
    }

    now = Date()
    let (coords, source) = resolveLocation(
        config: config, state: state, now: now, localTimeZone: localTZ)
    let (cycle, next) = solarSchedule(
        for: now,
        coords: coords,
        sunriseOffsetMinutes: config.sunriseOffsetMinutes,
        sunsetOffsetMinutes: config.sunsetOffsetMinutes,
        timeZone: localTZ
    )

    switch command {
    case .status:
        printSolarSummary(
            paths: paths, coords: coords, source: source, config: config, state: state,
            cycle: cycle, next: next, now: now)
        let darkLabel: String
        if let isDark = readDarkMode() {
            darkLabel = isDark ? "Dark" : "Light"
        } else {
            darkLabel = "Unknown"
        }
        let autoNote =
            (isAutoAppearanceEnabled() == true)
            ? " (Auto is on - will turn off on next switch)" : ""
        print("macOS mode:    \(darkLabel)\(autoNote)")
        return 0

    case .dryRun:
        printSolarSummary(
            paths: paths, coords: coords, source: source, config: config, state: state,
            cycle: cycle, next: next, now: now)
        if isIPLookupDue(config: config, state: state, now: now, localTimeZone: localTZ) {
            print("IP refresh:    would check IP location on a live run (skipped in dry-run)")
        }
        let modeName = cycle.shouldBeDark ? "Dark Mode" : "Light Mode"
        if needsTransition(state: state, current: cycle) {
            print("Action:        would switch macOS to \(modeName) and update state.json")
        } else {
            print(
                "Action:        none (already applied for \(cycle.period), cycle \(cycle.cycleDate))"
            )
        }
        return 0

    case .run, .force:
        let shouldApply = (command == .force) || needsTransition(state: state, current: cycle)
        var exitCode: Int32 = 0
        if shouldApply {
            if setDarkMode(cycle.shouldBeDark) {
                state.period = cycle.period
                state.cycleDate = cycle.cycleDate
                state.updatedAt = formatISO8601(now)
                stateDirty = true
                let modeName = cycle.shouldBeDark ? "Dark Mode" : "Light Mode"
                if command == .force || isatty(STDOUT_FILENO) != 0 {
                    print("Set macOS to \(modeName) (\(cycle.period), cycle \(cycle.cycleDate)).")
                }
            } else {
                exitCode = 1
            }
        } else if isatty(STDOUT_FILENO) != 0 {
            print("No change needed (\(cycle.period), cycle \(cycle.cycleDate)).")
        }
        if stateDirty {
            saveState(state, to: paths)
        }
        return exitCode

    case .help, .version, .uninstall, .menu, .defaultAction:
        return 0
    }
}

exit(main())
