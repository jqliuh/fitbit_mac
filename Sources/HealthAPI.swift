import Foundation

struct Measurement<Value> {
    let day: String
    let value: Value
}

struct SleepMeasurement {
    let day: String
    let totalMinutesAsleep: Int
    let deepSleepMinutes: Int?
    let deepSleepIsPartial: Bool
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
        async let sleep = query("sleep", field: "sleep.interval.civil_end_time", from: start, to: end,
                                token: accessToken, sourceFamily: "google-sources")
        async let heart = query("daily-resting-heart-rate", field: "daily_resting_heart_rate.date", from: start, to: end, token: accessToken)
        async let variability = query("daily-heart-rate-variability", field: "daily_heart_rate_variability.date", from: start, to: end, token: accessToken)
        return try await HealthSnapshot(
            sleep: Self.dailySleep(sleep),
            restingHeartRate: heart.compactMap { $0.dailyRestingHeartRate?.measurement }.max { $0.day < $1.day },
            hrv: variability.compactMap { $0.dailyHeartRateVariability?.measurement }.max { $0.day < $1.day },
            fetchedAt: .now
        )
    }

    private static func dailySleep(_ points: [Point]) -> SleepMeasurement? {
        let sessionsByDay = Dictionary(grouping: points.compactMap { $0.sleep?.session }, by: \.day)
        guard let day = sessionsByDay.keys.max(), let sessions = sessionsByDay[day] else { return nil }
        let deepMinutes = sessions.compactMap(\.deepSleepMinutes)
        return SleepMeasurement(
            day: day,
            totalMinutesAsleep: sessions.reduce(0) { $0 + $1.minutesAsleep },
            deepSleepMinutes: deepMinutes.isEmpty ? nil : deepMinutes.reduce(0, +),
            deepSleepIsPartial: !deepMinutes.isEmpty && deepMinutes.count < sessions.count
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

    private func query(_ type: String, field: String, from: String, to: String, token: String,
                       sourceFamily: String = "google-wearables") async throws -> [Point] {
        var url = URLComponents(string: "https://health.googleapis.com/v4/users/me/dataTypes/\(type)/dataPoints:reconcile")!
        let filters: [URLQueryItem] = [
            .init(name: "filter", value: "\(field) >= \"\(from)\" AND \(field) < \"\(to)\""),
            .init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/\(sourceFamily)")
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
    struct Session {
        let day: String
        let minutesAsleep: Int
        let deepSleepMinutes: Int?
    }

    struct Interval: Decodable {
        struct CivilEndTime: Decodable { let date: CivilDay }

        let endTime: String
        let endUtcOffset: String?
        let civilEndTime: CivilEndTime?

        var endDay: String? {
            if let civilEndTime { return civilEndTime.date.key }

            guard let date = Sleep.timestamp(endTime) else { return nil }
            let zone = endUtcOffset.flatMap { Double($0.dropLast()) }.flatMap { offset in
                abs(offset) <= 64_800 ? TimeZone(secondsFromGMT: Int(offset)) : nil
            } ?? .autoupdatingCurrent
            return HealthAPI.dayKey(date, zone: zone)
        }
    }

    struct Stage: Decodable {
        let type: String?
        let startTime: String?
        let endTime: String?
    }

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
    let stages: [Stage]?
    let summary: Summary?

    var session: Session? {
        guard let summary, let minutes = summary.minutesAsleep?.value, minutes > 0,
              let day = interval.endDay else { return nil }
        let deepMinutes = summary.deepSleepMinutes ?? deepMinutesFromStages
        return Session(day: day, minutesAsleep: minutes,
                       deepSleepMinutes: deepMinutes.flatMap { (0...minutes).contains($0) ? $0 : nil })
    }

    private var deepMinutesFromStages: Int? {
        guard let stages else { return nil }
        let deepStages = stages.filter { $0.type == "DEEP" }
        if deepStages.isEmpty {
            return stages.contains { $0.type == "LIGHT" || $0.type == "REM" } ? 0 : nil
        }

        var seconds: TimeInterval = 0
        for stage in deepStages {
            guard let startTime = stage.startTime, let endTime = stage.endTime,
                  let start = Self.timestamp(startTime), let end = Self.timestamp(endTime), end > start else {
                return nil
            }
            seconds += end.timeIntervalSince(start)
        }
        return Int((seconds / 60).rounded())
    }

    private static func timestamp(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        return iso.date(from: text)
    }
}
