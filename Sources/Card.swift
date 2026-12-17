import SwiftUI

@MainActor
final class CardModel: ObservableObject {
    private struct PendingConnection {
        let grant: GoogleGrant
        let accessToken: String
        let expiresAt: Date
    }

    @Published private(set) var snapshot: HealthSnapshot?
    @Published private(set) var today = HealthAPI.dayKey()
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published private(set) var needsReconnect = false
    @Published private(set) var savedConnectionBlocked = false
    @Published private(set) var project: String?
    @Published private var pending: PendingConnection?
    @Published var message: String?

    private var grant: GoogleGrant?
    private var accessToken: (value: String, expiresAt: Date)?
    private var lastAttempt: Date?
    private let api = HealthAPI()
    var onChange: (() -> Void)?
    var client: DesktopClient? { grant?.client }
    var canRetryConnection: Bool { pending != nil }
    var enableAPIURL: URL {
        var url = URLComponents(string: "https://console.cloud.google.com/apis/library/health.googleapis.com")!
        if let project { url.queryItems = [.init(name: "project", value: project)] }
        return url.url!
    }
    var displaySleep: String? {
        guard let sleep = snapshot?.sleep, sleep.day == today else { return nil }
        return Self.sleepText(sleep.totalMinutesAsleep)
    }

    func start() {
        guard !busy, !connected, pending == nil else { return }
        do {
            grant = try GrantKeychain.load()
            connected = grant != nil
            project = grant?.client.cloudProject
            if savedConnectionBlocked { message = nil }
            savedConnectionBlocked = false
            tick()
        } catch {
            savedConnectionBlocked = true
            setError(error)
        }
    }

    func tick() {
        let day = HealthAPI.dayKey()
        if day != today {
            today = day
            onChange?()
        }
        if lastAttempt.map({ Date.now.timeIntervalSince($0) >= 15 * 60 }) ?? true {
            refresh()
        }
    }

    func connect(_ client: DesktopClient) {
        guard !busy else { return }
        busy = true
        pending = nil
        project = client.cloudProject
        message = "Finish signing in with Google in your browser."
        Task {
            defer { busy = false }
            do {
                let (grant, token) = try await GoogleOAuth.authorize(client)
                pending = PendingConnection(grant: grant, accessToken: token.access_token,
                                            expiresAt: .now.addingTimeInterval(token.expires_in))
                try await finishConnecting()
            } catch {
                setError(error)
            }
        }
    }

    func retryConnection() {
        guard pending != nil, !busy else { return }
        busy = true
        message = "Checking Google Health access…"
        Task {
            defer { busy = false }
            do {
                try await finishConnecting()
            } catch {
                if case GoogleError.reconnect = error { pending = nil }
                if case GoogleError.clientRejected = error { pending = nil }
                setError(error)
            }
        }
    }

    private func finishConnecting() async throws {
        guard var connection = pending else { return }
        if connection.expiresAt.timeIntervalSinceNow <= 60 {
            let refreshed = try await GoogleOAuth.refresh(connection.grant)
            let grant = GoogleGrant(client: connection.grant.client,
                                    refreshToken: refreshed.refresh_token ?? connection.grant.refreshToken)
            connection = PendingConnection(grant: grant, accessToken: refreshed.access_token,
                                           expiresAt: .now.addingTimeInterval(refreshed.expires_in))
            pending = connection
        }
        try await api.verifyAccount(accessToken: connection.accessToken)
        try GrantKeychain.save(connection.grant)
        grant = connection.grant
        accessToken = (connection.accessToken, connection.expiresAt)
        pending = nil
        connected = true
        needsReconnect = false
        savedConnectionBlocked = false
        snapshot = nil
        onChange?()
        await fetch()
    }

    func refresh() {
        guard grant != nil, !busy, !needsReconnect else { return }
        busy = true
        Task {
            defer { busy = false }
            await fetch()
        }
    }

    func disconnect() {
        guard !busy, let grant else { return }
        do {
            try GrantKeychain.clear()
        } catch {
            setError(error)
            return
        }
        self.grant = nil
        accessToken = nil
        pending = nil
        project = nil
        connected = false
        needsReconnect = false
        snapshot = nil
        message = nil
        onChange?()
        busy = true
        Task {
            defer { busy = false }
            do {
                try await GoogleOAuth.revoke(grant.refreshToken)
            } catch {
                message = "Disconnected on this Mac. You can remove access in your Google Account."
            }
        }
    }

    private func fetch() async {
        lastAttempt = .now
        message = nil
        do {
            do {
                snapshot = try await api.snapshot(accessToken: token())
            } catch GoogleError.reconnect where accessToken != nil {
                accessToken = nil
                snapshot = try await api.snapshot(accessToken: token())
            }
            onChange?()
        } catch {
            if case GoogleError.reconnect = error { needsReconnect = true }
            setError(error)
        }
    }

    private func token() async throws -> String {
        if let accessToken, accessToken.expiresAt.timeIntervalSinceNow > 60 { return accessToken.value }
        accessToken = nil
        guard let grant else { throw GoogleError.reconnect }
        let token = try await GoogleOAuth.refresh(grant)
        if let newToken = token.refresh_token, !newToken.isEmpty, newToken != grant.refreshToken {
            let newGrant = GoogleGrant(client: grant.client, refreshToken: newToken)
            try GrantKeychain.save(newGrant)
            self.grant = newGrant
        }
        cache(token)
        return token.access_token
    }

    private func cache(_ token: GoogleToken) {
        accessToken = (token.access_token, Date.now.addingTimeInterval(token.expires_in))
    }

    private func setError(_ error: Error) {
        message = (error as? GoogleError)?.errorDescription
            ?? "Couldn’t fetch Google Health data. Try again when connected."
    }

    static func sleepText(_ minutes: Int) -> String {
        "\(minutes / 60)h \(minutes % 60)m"
    }
}

struct Card: View {
    static let width: CGFloat = 354

    @ObservedObject var model: CardModel
    let connect: () -> Void
    let retrySavedConnection: () -> Void
    let onHeightChange: (CGFloat) -> Void

    private let blue = Color(rgb: 0x185ABC)
    private let ink = Color(rgb: 0x202124)
    private let secondaryInk = Color(rgb: 0x495469)
    private let warningInk = Color(rgb: 0x795100)

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color(rgb: 0xDCE9FF), in: Circle())
                    .accessibilityHidden(true)
                Text("Google Health")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(blue)
            if model.connected {
                measurements
            } else {
                setup
            }
            if let message = model.message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(warningInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(rgb: 0xFFF2CC), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 21)
        .padding(.top, 21)
        .padding(.bottom, 16)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { geometry in
            ceil(geometry.size.height)
        } action: { height in
            onHeightChange(height)
        }
        .foregroundStyle(ink)
        .background(Color(rgb: 0xF8FAFF))
        .tint(blue)
        .environment(\.colorScheme, .light)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("Connect your Fitbit").font(.title2.weight(.semibold))
            Text("Show sleep duration, resting heart rate, and HRV automatically after your Fitbit syncs.")
                .font(.system(size: 13))
                .foregroundStyle(secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            Text("Use an OAuth Desktop app client from a Google Cloud project with the Health API enabled.")
                .font(.system(size: 12))
                .foregroundStyle(secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            if let project = model.project {
                Text("OAuth project: \(project)")
                    .font(.system(size: 11))
                    .foregroundStyle(secondaryInk)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if model.canRetryConnection {
                    Button("Retry connection", action: model.retryConnection)
                        .buttonStyle(.borderedProminent)
                    Button("Choose another file…", action: connect).buttonStyle(.bordered)
                } else if model.savedConnectionBlocked {
                    Button("Retry saved connection", action: retrySavedConnection).buttonStyle(.borderedProminent)
                    Button("Choose file…", action: connect).buttonStyle(.bordered)
                } else {
                    Button("Choose Google OAuth client…", action: connect).buttonStyle(.borderedProminent)
                }
            }
            .buttonBorderShape(.capsule)
            .disabled(model.busy)
            HStack(spacing: 15) {
                Link("Create OAuth client", destination: URL(string: "https://console.cloud.google.com/auth/overview/personal")!)
                Link("Enable Health API", destination: model.enableAPIURL)
            }
            .font(.system(size: 12))
            .foregroundStyle(blue)
        }
    }

    private var measurements: some View {
        let sleep = model.snapshot?.sleep
        let deepSleep = sleep?.deepSleepMinutes
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                metric("Total sleep", style: .sleep, value: sleep.map { CardModel.sleepText($0.totalMinutesAsleep) },
                       day: sleep?.day, highlighted: true)
                metric("Deep sleep", style: .deepSleep, value: deepSleep.map(CardModel.sleepText),
                       day: deepSleep == nil ? nil : sleep?.day, highlighted: true,
                       emptyText: "No stage data", partial: sleep?.deepSleepIsPartial == true)
            }
            HStack(alignment: .top, spacing: 8) {
                metric("Resting heart rate", style: .heart, value: model.snapshot?.restingHeartRate.map { "\($0.value) bpm" },
                       day: model.snapshot?.restingHeartRate?.day)
                metric("HRV", style: .variability, value: model.snapshot?.hrv.map { "\($0.value.formatted(.number.precision(.fractionLength(0...1)))) ms" },
                       day: model.snapshot?.hrv?.day)
            }
            HStack {
                if model.busy {
                    Text("Checking Google Health…")
                } else if model.snapshot?.isEmpty == true {
                    Text("No recent wearable data")
                } else if let snapshot = model.snapshot {
                    Text("Checked \(snapshot.fetchedAt.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Waiting for first sync")
                }
                Spacer()
                if model.needsReconnect {
                    Button("Reconnect", action: connect).disabled(model.busy)
                } else {
                    Button("Refresh", action: model.refresh).disabled(model.busy)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(secondaryInk)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
    }

    private func metric(_ title: String, style: MetricStyle, value: String?, day: String?, highlighted: Bool = false,
                        emptyText: String = "No recent data", partial: Bool = false) -> some View {
        let dayText = day.map { ($0 == model.today ? "Today" : $0) + (partial ? " · partial" : "") }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: style.symbol).accessibilityHidden(true)
                Text(title).lineLimit(1)
            }
            .font(.system(size: highlighted ? 12 : 11, weight: .semibold))
            .foregroundStyle(style.ink)
            Text(value ?? "—")
                .font(.system(size: highlighted ? 35 : 22, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(style.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(height: highlighted ? 44 : nil)
            Text(dayText ?? emptyText)
                .font(.system(size: 11))
                .foregroundStyle(partial || (day != nil && day != model.today) ? warningInk : secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(style.surface, in: RoundedRectangle(cornerRadius: 17))
    }
}

private struct MetricStyle {
    let symbol: String
    let ink: Color
    let surface: Color

    static let sleep = Self(symbol: "moon.stars.fill", ink: Color(rgb: 0x185ABC), surface: Color(rgb: 0xDCE9FF))
    static let deepSleep = Self(symbol: "moon.zzz.fill", ink: Color(rgb: 0x185ABC), surface: Color(rgb: 0xE8F0FE))
    static let heart = Self(symbol: "heart.fill", ink: Color(rgb: 0xA52B25), surface: Color(rgb: 0xFCE8E6))
    static let variability = Self(symbol: "waveform", ink: Color(rgb: 0x137333), surface: Color(rgb: 0xE1F3E6))
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}
