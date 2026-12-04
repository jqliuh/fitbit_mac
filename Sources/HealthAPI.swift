import Foundation

struct Measurement<Value> {
    let day: String
    let value: Value
}

struct SleepMeasurement {
    let day: String
    let minutesAsleep: Int
    let deepSleepMinutes: Int?
}

struct HealthSnapshot {
    let sleep: SleepMeasurement?
    let restingHeartRate: Measurement<Int>?
    let hrv: Measurement<Double>?
    let fetchedAt: Date

    var isEmpty: Bool { sleep == nil && restingHeartRate == nil && hrv == nil }
}

struct HealthAPI {
    let session: URLSession

    init(session: URLSession = GoogleHTTP.session) {
        self.session = session
    }

    func snapshot(accessToken: String, now: Date = .now) async throws -> HealthSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let from = calendar.date(byAdding: .day, value: -7, to: now) ?? now
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        let start = Self.dayKey(from)
        let end = Self.dayKey(tomorrow)
        async let sleep = query("sleep", field: "sleep.interval.civil_end_time", from: start, to: end, token: accessToken)
        async let heart = query("daily-resting-heart-rate", field: "daily_resting_heart_rate.date", from: start, to: end, token: accessToken)
        async let variability = query("daily-heart-rate-variability", field: "daily_heart_rate_variability.date", from: start, to: end, token: accessToken)
        return try await HealthSnapshot(
            sleep: sleep.compactMap { $0.sleep?.measurement }.max { $0.day < $1.day },
            restingHeartRate: heart.compactMap { $0.dailyRestingHeartRate?.measurement }.max { $0.day < $1.day },
            hrv: variability.compactMap { $0.dailyHeartRateVariability?.measurement }.max { $0.day < $1.day },
            fetchedAt: .now
        )
    }

    func verifyAccount(accessToken: String) async throws {
        _ = try await get(URL(string: "https://health.googleapis.com/v4/users/me/identity")!, token: accessToken)
    }

    static func dayKey(_ date: Date = .now, zone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func query(_ type: String, field: String, from: String, to: String, token: String) async throws -> [Point] {
        var url = URLComponents(string: "https://health.googleapis.com/v4/users/me/dataTypes/\(type)/dataPoints:reconcile")!
        let filters: [URLQueryItem] = [
            .init(name: "filter", value: "\(field) >= \"\(from)\" AND \(field) < \"\(to)\""),
            .init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/google-wearables")
        ]
        var points: [Point] = []
        var pageToken: String?
        var seen = Set<String>()
        repeat {
            url.queryItems = filters
            if let pageToken { url.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let page = try JSONDecoder().decode(Page.self, from: await get(url.url!, token: token))
            points.append(contentsOf: page.dataPoints ?? [])
            pageToken = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let pageToken, !seen.insert(pageToken).inserted || seen.count > 10 {
                throw GoogleError.response
            }
        } while pageToken != nil
        return points
    }

    private func get(_ url: URL, token: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, status) = try await GoogleHTTP.send(request, using: session)
        if status == 200 { return data }
        if status == 401 { throw GoogleError.reconnect }
        let error = try? JSONDecoder().decode(APIError.self, from: data).error
        let reasons = error?.details?.compactMap(\.reason) ?? []
        if reasons.contains("ACCOUNT_NOT_LINKED") || error?.message?.contains("Could not mint UberMint from GaiaMint") == true {
            throw GoogleError.unlinked
        }
        if status == 403 {
            if reasons.contains("SERVICE_DISABLED") { throw GoogleError.apiDisabled }
            if reasons.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT") { throw GoogleError.missingPermissions }
            throw GoogleError.apiDenied
        }
        throw GoogleError.response
    }
}

private struct APIError: Decodable {
    struct Details: Decodable {
        struct Reason: Decodable { let reason: String? }
        let details: [Reason]?
        let message: String?
    }
    let error: Details
}

private struct Page: Decodable {
    let dataPoints: [Point]?
    let nextPageToken: String?
}

private struct Point: Decodable {
    let sleep: Sleep?
    let dailyRestingHeartRate: RestingHeartRate?
    let dailyHeartRateVariability: HRV?
}

private struct CivilDay: Decodable {
    let year: Int
    let month: Int
    let day: Int

    var key: String { String(format: "%04d-%02d-%02d", year, month, day) }
}

private struct APIInteger: Decodable {
    let value: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self), let value = Int(string) {
            self.value = value
        } else {
            value = try container.decode(Int.self)
        }
    }
}

private struct RestingHeartRate: Decodable {
    let date: CivilDay
    let beatsPerMinute: APIInteger

    var measurement: Measurement<Int>? {
        beatsPerMinute.value > 0 ? Measurement(day: date.key, value: beatsPerMinute.value) : nil
    }
}

private struct HRV: Decodable {
    let date: CivilDay
    let averageHeartRateVariabilityMilliseconds: Double?

    var measurement: Measurement<Double>? {
        guard let value = averageHeartRateVariabilityMilliseconds, value.isFinite, value > 0 else { return nil }
        return Measurement(day: date.key, value: value)
    }
}

private struct Sleep: Decodable {
    struct Interval: Decodable {
        let endTime: String
        let endUtcOffset: String?
    }
    struct Metadata: Decodable { let mainSleep: Bool? }
    struct Summary: Decodable {
        struct StageSummary: Decodable {
            let type: String?
            let minutes: APIInteger?
        }

        let minutesAsleep: APIInteger?
        let stagesSummary: [StageSummary]?

        var deepSleepMinutes: Int? {
            stagesSummary?.first { $0.type == "DEEP" }?.minutes?.value
        }
    }

    let interval: Interval
    let metadata: Metadata?
    let summary: Summary?

    var measurement: SleepMeasurement? {
        guard metadata?.mainSleep == true, let summary,
              let minutes = summary.minutesAsleep?.value, minutes > 0 else { return nil }
        let iso = ISO8601DateFormatter()
        var date = iso.date(from: interval.endTime)
        if date == nil {
            iso.formatOptions.insert(.withFractionalSeconds)
            date = iso.date(from: interval.endTime)
        }
        guard let date else { return nil }
        let zone = interval.endUtcOffset.flatMap { Double($0.dropLast()) }.flatMap { offset in
            abs(offset) <= 64_800 ? TimeZone(secondsFromGMT: Int(offset)) : nil
        } ?? .autoupdatingCurrent
        let deepMinutes = summary.deepSleepMinutes.flatMap { (0...minutes).contains($0) ? $0 : nil }
        return SleepMeasurement(day: HealthAPI.dayKey(date, zone: zone),
                                minutesAsleep: minutes, deepSleepMinutes: deepMinutes)
    }
}
