import Foundation

/// Characters a query value keeps as they are (RFC 3986 unreserved); everything else is
/// percent-encoded, `+` and non-ASCII letters included.
private let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
)

/// The eligibility URL for one shopper, or nil when there is no id to ask about
/// (`eligibility_v1.json`).
public func eligibilityURL(host: URL, organization: String, shopperId: String?) -> URL? {
    let id = shopperId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !id.isEmpty,
          let org = organization.addingPercentEncoding(withAllowedCharacters: unreserved),
          let shopper = id.addingPercentEncoding(withAllowedCharacters: unreserved)
    else {
        return nil
    }
    var base = host.absoluteString
    while base.hasSuffix("/") {
        base.removeLast()
    }
    return URL(string: "\(base)/api/public/\(org)/eligibility?shopper=\(shopper)")
}

/// `enabled` of a 200 response's JSON body; nil for anything that is not an answer.
public func parseEligibility(status: Int, body: String) -> Bool? {
    guard status == 200 else {
        return nil
    }
    struct Answer: Decodable {
        let enabled: Bool?
    }
    return (try? JSONDecoder().decode(Answer.self, from: Data(body.utf8)))?.enabled
}

/// Where an answer is stored: this prefix and the eligibility URL (`eligibility_v1.json`).
public let eligibilityStoragePrefix = "bisky:eligible:"

/// A stored value read back as the previous answer; nil for nothing or anything else.
public func storedEligibility(_ value: String?) -> Bool? {
    switch value {
    case "1": return true
    case "0": return false
    default: return nil
    }
}

/// Where answers are kept across launches. `UserDefaultsEligibilityStorage` by default.
public protocol BiskyEligibilityStorage: Sendable {
    func string(forKey key: String) -> String?
    func set(_ value: String, forKey key: String)
}

/// Answers in `UserDefaults`: the standard one, or the suite named.
public struct UserDefaultsEligibilityStorage: BiskyEligibilityStorage {
    public let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func string(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    public func set(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}

/// Whether to show the shopper the assistant at all (holdout tests, since 2.7.0).
///
/// During a retailer's holdout test a share of its shoppers never sees the assistant, so the
/// test can compare what they order with everyone else. Ask before you draw any entry point (a
/// home tile, a search bar button, a chat link) and draw none when the answer is false:
///
/// ```swift
/// let show = await BiskyEligibility.isEnabled(organization: "suppy", shopperId: customer.id)
/// ```
///
/// The same rules as every Bisky SDK (`eligibility_v1.json`): no shopper id answers true without
/// a request; an answer is kept 10 minutes and calls for the same shopper meanwhile share it; each
/// answer is kept in `UserDefaults` across launches; when Bisky cannot answer (offline, a timeout,
/// an error) the shopper's last answer stands (in memory, else stored, from any earlier launch),
/// else true. Retailers without a test always get true.
public enum BiskyEligibility {
    /// How long an answer is kept, as the server says (`max-age`).
    public static let cacheSeconds: TimeInterval = 600

    /// One HTTP answer: its status and body. For tests or a custom network stack.
    public typealias Fetch = @Sendable (URL) async throws -> (status: Int, body: String)

    /// False only for a shopper in the holdout group of the retailer's running test. Never throws.
    /// `storage`: where answers are kept across launches; `UserDefaults.standard` when nil.
    public static func isEnabled(
        organization: String,
        shopperId: String?,
        host: URL = BiskyAgentController.defaultHost,
        timeout: TimeInterval = 3,
        storage: (any BiskyEligibilityStorage)? = nil,
        fetch: Fetch? = nil
    ) async -> Bool {
        guard let url = eligibilityURL(host: host, organization: organization, shopperId: shopperId) else {
            return true
        }
        return await EligibilityStore.shared.answer(
            url, timeout: timeout, storage: storage, fetch: fetch ?? httpGet(timeout: timeout)
        )
    }

    /// Forgets the answers in memory (a shopper signed out); stored answers stay.
    public static func clear() async {
        await EligibilityStore.shared.clear()
    }

    /// The request `isEnabled` sends: it gives up after `timeout` seconds, the caller's.
    static func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: max(timeout, 0.1)
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func httpGet(timeout: TimeInterval) -> Fetch {
        { url in
            let (data, response) = try await URLSession.shared.data(for: request(url, timeout: timeout))
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
        }
    }
}

/// The answers of this app session, and the requests under way, one per shopper URL.
actor EligibilityStore {
    static let shared = EligibilityStore()

    private var answers: [URL: (enabled: Bool, at: Date)] = [:]
    private var asking: [URL: Task<Bool, Never>] = [:]
    /// The clock; replaced in tests.
    var now: @Sendable () -> Date = { Date() }
    /// Where answers are kept when the caller gives no storage; replaced in tests.
    var defaultStorage: any BiskyEligibilityStorage = UserDefaultsEligibilityStorage()

    func setClock(_ clock: @escaping @Sendable () -> Date) {
        now = clock
    }

    func setDefaultStorage(_ storage: any BiskyEligibilityStorage) {
        defaultStorage = storage
    }

    func answer(
        _ url: URL,
        timeout: TimeInterval,
        storage: (any BiskyEligibilityStorage)?,
        fetch: @escaping BiskyEligibility.Fetch
    ) async -> Bool {
        if let known = answers[url], now().timeIntervalSince(known.at) < BiskyEligibility.cacheSeconds {
            return known.enabled
        }
        if let pending = asking[url] {
            return await pending.value
        }
        let store = storage ?? defaultStorage
        let task = Task<Bool, Never> {
            let answer = await Self.ask(url, timeout: timeout, fetch: fetch)
            return self.settle(url, answer, store)
        }
        asking[url] = task
        return await task.value
    }

    private func settle(_ url: URL, _ answer: Bool?, _ store: any BiskyEligibilityStorage) -> Bool {
        asking[url] = nil
        let key = eligibilityStoragePrefix + url.absoluteString
        guard let answer else {
            return answers[url]?.enabled ?? storedEligibility(store.string(forKey: key)) ?? true
        }
        answers[url] = (answer, now())
        store.set(answer ? "1" : "0", forKey: key)
        return answer
    }

    func clear() {
        answers.removeAll()
        asking.removeAll()
    }

    private static func ask(_ url: URL, timeout: TimeInterval, fetch: @escaping BiskyEligibility.Fetch) async -> Bool? {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                guard let (status, body) = try? await fetch(url) else {
                    return nil
                }
                return parseEligibility(status: status, body: body)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
