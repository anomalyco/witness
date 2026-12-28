import Foundation

/// Exact NOAA / Jean Meeus (Astronomical Algorithms, Ch. 25) solar position calculator.
/// Computes refraction-corrected apparent elevation/zenith, azimuth clockwise from true north,
/// two-pass UTC sunrise/sunset/solar noon, daylight phase, and ENU / ARKit Y-up unit vectors.
enum SunPosition {
    private static let degToRad = Double.pi / 180.0
    private static let radToDeg = 180.0 / Double.pi
    /// Standard official sunrise/sunset zenith angle (90° + 34' refraction + 16' solar semidiameter).
    private static let sunriseZenithDeg = 90.833
    /// Julian Day of the Unix epoch (1970-01-01T00:00:00Z).
    private static let unixEpochJD = 2_440_587.5
    /// Julian Day of J2000.0 (2000-01-01T12:00:00Z).
    private static let j2000JD = 2_451_545.0
    private static let secondsPerDay = 86_400.0

    private static let utcISOStyle = Date.ISO8601FormatStyle(
        dateSeparator: .dash,
        dateTimeSeparator: .standard,
        timeSeparator: .colon,
        includingFractionalSeconds: false,
        timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt
    )

    private struct SolarCoordinates {
        let rightAscensionDeg: Double
        let declinationDeg: Double
        let declinationRad: Double
        let equationOfTimeMin: Double
    }

    static func compute(
        date: Date,
        latitude: Double,
        longitude: Double,
        altitudeM: Double = 0,
        trueHeadingDeg: Double? = nil
    ) -> SunPositionInfo {
        let lat = latitude.isFinite ? min(max(latitude, -90.0), 90.0) : 0.0
        let lon = longitude.isFinite ? normalizeLongitude(longitude) : 0.0
        let alt = altitudeM.isFinite ? altitudeM : 0.0
        let heading = trueHeadingDeg.flatMap { $0.isFinite ? wrap360($0) : nil }

        let unix = date.timeIntervalSince1970
        let safeUnix = unix.isFinite ? unix : 0.0
        let safeDate = unix.isFinite ? date : Date(timeIntervalSince1970: 0)

        let jd = unixEpochJD + safeUnix / secondsPerDay
        let t = julianCentury(fromJD: jd)
        let coords = solarCoordinates(julianCentury: t)

        // Minutes elapsed since 00:00:00 UTC of the date's UTC day.
        let dayStartUnix = floor(safeUnix / secondsPerDay) * secondsPerDay
        let utcMinutes = (safeUnix - dayStartUnix) / 60.0

        // True solar time (minutes in [0, 1440)) and hour angle (degrees in [-180, 180)).
        let trueSolarTime = positiveMod(utcMinutes + coords.equationOfTimeMin + 4.0 * lon, 1440.0)
        let hourAngleDeg = trueSolarTime / 4.0 - 180.0
        let haRad = hourAngleDeg * degToRad
        let latRad = lat * degToRad
        let declRad = coords.declinationRad

        let sinLat = sin(latRad)
        let cosLat = cos(latRad)
        let sinDecl = sin(declRad)
        let cosDecl = cos(declRad)
        let sinHA = sin(haRad)
        let cosHA = cos(haRad)

        // Geometric solar zenith and elevation.
        let cosZenith = min(max(sinLat * sinDecl + cosLat * cosDecl * cosHA, -1.0), 1.0)
        let geomZenithDeg = acos(cosZenith) * radToDeg
        let geomElevationDeg = 90.0 - geomZenithDeg

        // NOAA atmospheric refraction correction (degrees).
        let refractionDeg = atmosphericRefractionDeg(geometricElevationDeg: geomElevationDeg)
        let apparentElevationDeg = geomElevationDeg + refractionDeg
        let apparentZenithDeg = 90.0 - apparentElevationDeg

        // Azimuth clockwise from true north [0, 360) via atan2 (singularity-free at noon/midnight/poles).
        let east = -cosDecl * sinHA
        let north = sinDecl * cosLat - cosDecl * sinLat * cosHA
        let azimuthDeg: Double
        if hypot(east, north) < 1e-12 {
            azimuthDeg = lat >= 0 ? 180.0 : 0.0
        } else {
            azimuthDeg = wrap360(atan2(east, north) * radToDeg)
        }

        // Two-pass NOAA solar noon, sunrise, and sunset anchored to the local mean solar day
        // so dates do not shift by ±1 day when the local date differs from UTC.
        let solarDayStartUnix = floor((safeUnix + lon * 240.0) / secondsPerDay) * secondsPerDay
        let jd0 = unixEpochJD + solarDayStartUnix / secondsPerDay
        let noonMin = solarNoonUTCMinutes(jd0: jd0, longitudeDeg: lon)
        let sunriseMin = sunriseSetUTCMinutes(isRise: true, jd0: jd0, latitudeDeg: lat, longitudeDeg: lon)
        let sunsetMin = sunriseSetUTCMinutes(isRise: false, jd0: jd0, latitudeDeg: lat, longitudeDeg: lon)

        let solarNoonISO = formatUTC(Date(timeIntervalSince1970: solarDayStartUnix + noonMin * 60.0))
        let sunriseISO = sunriseMin.map { formatUTC(Date(timeIntervalSince1970: solarDayStartUnix + $0 * 60.0)) }
        let sunsetISO = sunsetMin.map { formatUTC(Date(timeIntervalSince1970: solarDayStartUnix + $0 * 60.0)) }

        // Unit direction vector in East-North-Up (ENU) from apparent elevation & azimuth.
        let elRad = apparentElevationDeg * degToRad
        let azRad = azimuthDeg * degToRad
        let cosEl = cos(elRad)
        let sinEl = sin(elRad)
        let directionENU = normalized3(cosEl * sin(azRad), cosEl * cos(azRad), sinEl)

        // Unit direction vector in ARKit Y-up world space when world -Z points along trueHeadingDeg.
        let directionWorldYUp: [Double]? = heading.map { hdg in
            let relRad = (azimuthDeg - hdg) * degToRad
            return normalized3(cosEl * sin(relRad), sinEl, -cosEl * cos(relRad))
        }

        return SunPositionInfo(
            timestampISO: formatUTC(safeDate),
            latitude: lat,
            longitude: lon,
            altitudeM: alt,
            azimuthDeg: azimuthDeg,
            elevationDeg: apparentElevationDeg,
            zenithDeg: apparentZenithDeg,
            sunriseUTC: sunriseISO,
            sunsetUTC: sunsetISO,
            solarNoonUTC: solarNoonISO,
            phase: daylightPhase(elevationDeg: geomElevationDeg),
            directionENU: directionENU,
            directionWorldYUp: directionWorldYUp,
            trueHeadingDeg: heading
        )
    }

    // MARK: - NOAA / Meeus Core

    private static func julianCentury(fromJD jd: Double) -> Double {
        (jd - j2000JD) / 36_525.0
    }

    private static func solarCoordinates(julianCentury t: Double) -> SolarCoordinates {
        // Geometric mean longitude of the sun (deg).
        let l0 = wrap360(280.46646 + t * (36_000.76983 + t * 0.0003032))
        // Geometric mean anomaly of the sun (deg).
        let m = wrap360(357.52911 + t * (35_999.05029 - 0.0001537 * t))
        let mRad = m * degToRad

        // Eccentricity of Earth's orbit.
        let e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)

        // Sun equation of center (deg).
        let c = sin(mRad) * (1.914602 - t * (0.004817 + 0.000014 * t))
            + sin(2.0 * mRad) * (0.019993 - 0.000101 * t)
            + sin(3.0 * mRad) * 0.000289

        // True and apparent solar longitude (deg), accounting for aberration and lunar-node nutation.
        let trueLon = l0 + c
        let omegaRad = (125.04 - 1934.136 * t) * degToRad
        let apparentLon = trueLon - 0.00569 - 0.00478 * sin(omegaRad)
        let lambdaRad = apparentLon * degToRad

        // Mean and corrected obliquity of the ecliptic (deg).
        let meanObliqSec = 21.448 - t * (46.8150 + t * (0.00059 - t * 0.001813))
        let meanObliqDeg = 23.0 + (26.0 + meanObliqSec / 60.0) / 60.0
        let corrObliqDeg = meanObliqDeg + 0.00256 * cos(omegaRad)
        let epsRad = corrObliqDeg * degToRad

        // Right ascension and declination.
        let sinLambda = sin(lambdaRad)
        let cosLambda = cos(lambdaRad)
        let raDeg = wrap360(atan2(cos(epsRad) * sinLambda, cosLambda) * radToDeg)
        let sinDecl = min(max(sin(epsRad) * sinLambda, -1.0), 1.0)
        let declRad = asin(sinDecl)
        let declDeg = declRad * radToDeg

        // Equation of time (minutes).
        let tanHalfEps = tan(epsRad * 0.5)
        let y = tanHalfEps * tanHalfEps
        let l0Rad = l0 * degToRad
        let sin2L0 = sin(2.0 * l0Rad)
        let cos2L0 = cos(2.0 * l0Rad)
        let sin4L0 = sin(4.0 * l0Rad)
        let sinM = sin(mRad)
        let sin2M = sin(2.0 * mRad)

        let eotRad = y * sin2L0
            - 2.0 * e * sinM
            + 4.0 * e * y * sinM * cos2L0
            - 0.5 * y * y * sin4L0
            - 1.25 * e * e * sin2M
        let eotMin = 4.0 * eotRad * radToDeg

        return SolarCoordinates(
            rightAscensionDeg: raDeg,
            declinationDeg: declDeg,
            declinationRad: declRad,
            equationOfTimeMin: eotMin
        )
    }

    /// NOAA approximate atmospheric refraction correction in degrees (standard atmosphere).
    private static func atmosphericRefractionDeg(geometricElevationDeg elev: Double) -> Double {
        let arcsec: Double
        if elev > 85.0 {
            arcsec = 0.0
        } else if elev > 5.0 {
            let te = tan(elev * degToRad)
            let te2 = te * te
            arcsec = 58.1 / te - 0.07 / (te * te2) + 0.000086 / (te * te2 * te2)
        } else if elev > -0.575 {
            arcsec = 1735.0 + elev * (-518.2 + elev * (103.4 + elev * (-12.79 + elev * 0.711)))
        } else if elev > -89.999 {
            let te = tan(elev * degToRad)
            arcsec = abs(te) > 1e-12 ? -20.774 / te : 0.0
        } else {
            arcsec = 0.0
        }
        return arcsec / 3600.0
    }

    private static func solarNoonUTCMinutes(jd0: Double, longitudeDeg: Double) -> Double {
        let t1 = julianCentury(fromJD: jd0 + 0.5 - longitudeDeg / 360.0)
        let eot1 = solarCoordinates(julianCentury: t1).equationOfTimeMin
        let approxMin = 720.0 - 4.0 * longitudeDeg - eot1
        let t2 = julianCentury(fromJD: jd0 + approxMin / 1440.0)
        let eot2 = solarCoordinates(julianCentury: t2).equationOfTimeMin
        return 720.0 - 4.0 * longitudeDeg - eot2
    }

    private static func sunriseSetUTCMinutes(
        isRise: Bool,
        jd0: Double,
        latitudeDeg: Double,
        longitudeDeg: Double
    ) -> Double? {
        let sign = isRise ? 1.0 : -1.0
        let t1 = julianCentury(fromJD: jd0 + 0.5 - longitudeDeg / 360.0)
        let c1 = solarCoordinates(julianCentury: t1)
        guard let ha1 = sunriseHourAngleDeg(latitudeDeg: latitudeDeg, declinationRad: c1.declinationRad) else {
            return nil
        }
        let utc1 = 720.0 - 4.0 * (longitudeDeg + sign * ha1) - c1.equationOfTimeMin

        let t2 = julianCentury(fromJD: jd0 + utc1 / 1440.0)
        let c2 = solarCoordinates(julianCentury: t2)
        guard let ha2 = sunriseHourAngleDeg(latitudeDeg: latitudeDeg, declinationRad: c2.declinationRad) else {
            return nil
        }
        let utc2 = 720.0 - 4.0 * (longitudeDeg + sign * ha2) - c2.equationOfTimeMin
        return utc2.isFinite ? utc2 : nil
    }

    /// Returns positive sunrise hour angle in degrees, or `nil` during polar day/night (`|cos(HA)| > 1`).
    private static func sunriseHourAngleDeg(latitudeDeg: Double, declinationRad: Double) -> Double? {
        let latRad = latitudeDeg * degToRad
        let denom = cos(latRad) * cos(declinationRad)
        guard abs(denom) > 1e-12 else { return nil }
        let cosHA = (cos(sunriseZenithDeg * degToRad) - sin(latRad) * sin(declinationRad)) / denom
        guard cosHA.isFinite, abs(cosHA) <= 1.0 else { return nil }
        return acos(cosHA) * radToDeg
    }

    private static func daylightPhase(elevationDeg: Double) -> String {
        if elevationDeg > 6.0 { return "day" }
        if elevationDeg >= -0.833 { return "golden_hour" }
        if elevationDeg >= -4.0 { return "blue_hour" }
        if elevationDeg >= -6.0 { return "civil_twilight" }
        return "night"
    }

    // MARK: - Helpers

    private static func positiveMod(_ x: Double, _ m: Double) -> Double {
        let r = x.truncatingRemainder(dividingBy: m)
        let v = r < 0 ? r + m : r
        return v >= m ? 0.0 : v
    }

    private static func wrap360(_ deg: Double) -> Double {
        positiveMod(deg, 360.0)
    }

    private static func normalizeLongitude(_ lon: Double) -> Double {
        if lon >= -180.0 && lon <= 180.0 { return lon }
        return positiveMod(lon + 180.0, 360.0) - 180.0
    }

    private static func normalized3(_ x: Double, _ y: Double, _ z: Double) -> [Double] {
        let len = (x * x + y * y + z * z).squareRoot()
        guard len.isFinite, len > 1e-15 else { return [0.0, 0.0, 1.0] }
        return [x / len, y / len, z / len]
    }

    private static func formatUTC(_ date: Date) -> String {
        date.formatted(utcISOStyle)
    }
}
