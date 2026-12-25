import Foundation

/// Lightweight, privacy-friendly app analytics.
/// All data is anonymous (random UUID, no hardware ID, no user content).
/// Requests are fire-and-forget: failures are silently ignored.
///
/// 只在用户打开「发送匿名使用统计」（设置 → 通用）时才发。每个事件都从 `send` 这一个口子出去，开关也只在那里判：
/// 关着时不发请求、不排队补发，也不生成随机编号。发什么、不发什么写在官网隐私政策（privacy.html）里，加事件要同步改那一页。
final class AnalyticsService {
    static let shared = AnalyticsService()

    /// 发一条事件的 JSON；completion(true) = 服务器收下了。单测换成记录器。
    typealias Transport = (_ body: Data, _ completion: @escaping (Bool) -> Void) -> Void

    private let defaults: UserDefaults
    private let transport: Transport
    private let stateQueue = DispatchQueue(label: "com.vowky.analytics.state")
    private var dauDateInFlight: String?
    /// 开关的写入和「看开关 → 取编号 → 交给发送」互斥：关掉一返回，就不会再有事件发出、也不会再冒出编号
    /// （有的事件在音频处理队列上报，和主线程上的开关会撞上）。可重入：发送的回调里可能又走回来。
    private static let switchLock = NSRecursiveLock()

    init(defaults: UserDefaults = .standard, transport: Transport? = nil) {
        self.defaults = defaults
        self.transport = transport ?? Self.makeLiveTransport()
        if !Self.isEnabled(defaults) { Self.forgetDevice(defaults) }
    }

    private static func makeLiveTransport() -> Transport {
        // 单测宿主（XCTest）里一律不发：否则测试会把事件真打到线上统计后台
        if NSClassFromString("XCTestCase") != nil { return { _, completion in completion(false) } }
        let endpoint = URL(string: "https://analytics.vowky.com/api/app/event")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        return { body, completion in
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            session.dataTask(with: request) { _, response, error in
                completion(error == nil &&
                    (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0))
            }.resume()
        }
    }

    // MARK: - 开关

    static let enabledKey = "anonymousUsageStatsEnabled"
    /// 没动过开关的人（含从旧版升上来的）按这个算。
    static let enabledByDefault = false

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? enabledByDefault
    }

    /// 关掉时把本机的随机编号一起删掉：以后再打开是一个新编号，和之前发过的对不上。
    static func setEnabled(_ enabled: Bool, _ defaults: UserDefaults = .standard) {
        switchLock.lock(); defer { switchLock.unlock() }
        defaults.set(enabled, forKey: enabledKey)
        if !enabled { forgetDevice(defaults) }
    }

    private static func forgetDevice(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: deviceIdKey)
        defaults.removeObject(forKey: lastDAUKey)
    }

    // MARK: - Device ID (anonymous UUID, generated once)

    private static let deviceIdKey = "analytics_device_id"
    private static let lastDAUKey = "analytics_last_dau_date"

    private var deviceId: String {
        if let existing = defaults.string(forKey: Self.deviceIdKey) {
            return existing
        }
        let id = UUID().uuidString
        defaults.set(id, forKey: Self.deviceIdKey)
        return id
    }

    // MARK: - Public API

    /// Call once at app launch. Only sends on the very first launch.
    /// 首次启动时开关关着就算过去了：以后再打开也不补发这一条。
    func trackInstall() {
        let key = "analytics_install_sent"
        guard !defaults.bool(forKey: key) else { return }
        guard Self.isEnabled(defaults) else {
            defaults.set(true, forKey: key)
            return
        }

        send(["event": "install"]) { [defaults] success in
            if success {
                defaults.set(true, forKey: key)
            }
        }
    }

    /// Call at every app launch. Only sends once per calendar day.
    func trackDAU() {
        guard Self.isEnabled(defaults) else { return }
        let key = Self.lastDAUKey
        let today = Self.todayString()
        let shouldSend = stateQueue.sync { () -> Bool in
            guard defaults.string(forKey: key) != today else { return false }
            guard dauDateInFlight != today else { return false }
            dauDateInFlight = today
            return true
        }
        guard shouldSend else { return }

        send(["event": "dau"]) { success in
            self.stateQueue.async {
                if success, Self.isEnabled(self.defaults) {
                    self.defaults.set(today, forKey: key)
                }
                if self.dauDateInFlight == today {
                    self.dauDateInFlight = nil
                }
            }
        }
    }

    /// Generic event: `event` must be snake_case, ≤32 chars (server truncates);
    /// `data` must stay small (≤512 chars serialized) and must never contain
    /// user content, URLs, or file names.
    func track(_ event: String, data: [String: Any]? = nil) {
        trackActiveUse()
        var body: [String: Any] = ["event": event]
        if let data { body["data"] = data }
        send(body)
    }

    /// Call after each successful recognition.
    func trackRecognition() {
        trackActiveUse()
        send(["event": "recognition"])
    }

    // MARK: - Private

    /// 所有事件唯一的出口。随机编号在这里才补上：开关关着时连编号都不生成。
    private func send(_ body: [String: Any], completion: ((Bool) -> Void)? = nil) {
        Self.switchLock.lock(); defer { Self.switchLock.unlock() }
        guard Self.isEnabled(defaults) else {
            completion?(false)
            return
        }
        var enrichedBody = body
        enrichedBody["device_id"] = deviceId
        enrichedBody["app_version"] = enrichedBody["app_version"] ?? appVersion
        enrichedBody["os_version"] = enrichedBody["os_version"] ?? osVersion

        guard let data = try? JSONSerialization.data(withJSONObject: enrichedBody) else {
            completion?(false)
            return
        }
        transport(data) { completion?($0) }
    }

    private static func todayString() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.timeZone = TimeZone.current
        return fmt.string(from: Date())
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    private var osVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }

    private func trackActiveUse() {
        trackDAU()
    }
}

// MARK: - UsageTrackerProtocol

extension AnalyticsService: UsageTrackerProtocol {
    func trackVoiceStart() {
        trackActiveUse()
        send(["event": "voice_start"])
    }

    func trackVoiceComplete(durationMs: Int, charCount: Int) {
        trackActiveUse()
        send([
            "event": "voice_complete",
            "data": ["duration_ms": durationMs, "char_count": charCount],
        ])
    }

    func trackVoiceCancel() {
        trackActiveUse()
        send(["event": "voice_cancel"])
    }

    func trackVoiceFailure() {
        trackActiveUse()
        send(["event": "voice_failure"])
    }

    func trackRecovery() {
        trackActiveUse()
        send(["event": "recovery"])
    }

    func trackHotkeyChange() {
        trackActiveUse()
        send(["event": "hotkey_change"])
    }

    func trackHistorySearch() {
        trackActiveUse()
        send(["event": "history_search"])
    }

    func trackHistoryCopy() {
        trackActiveUse()
        send(["event": "history_copy"])
    }
}
