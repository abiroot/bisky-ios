@testable import Bisky
import Foundation
import XCTest

/// A device's storage between launches, in memory: UserDefaults would carry answers across tests.
final class MemoryEligibilityStorage: BiskyEligibilityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String]

    init(_ map: [String: String] = [:]) {
        self.map = map
    }

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return map[key]
    }

    func set(_ value: String, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        map[key] = value
    }
}

/// isEnabled, the contract every Bisky SDK implements (eligibility_v1.json, SDKS.md 2.2).
final class EligibilityTests: XCTestCase {
    private let storedKey =
        "bisky:eligible:https://bisky.ai/api/public/suppy/eligibility?shopper=customer-42"
    private let offline: BiskyEligibility.Fetch = { _ in throw URLError(.notConnectedToInternet) }

    override func setUp() async throws {
        await BiskyEligibility.clear()
        await EligibilityStore.shared.setClock { Date() }
        await EligibilityStore.shared.setDefaultStorage(MemoryEligibilityStorage())
    }

    private func storage() throws -> [String: Any] {
        try XCTUnwrap(Fixture.object("eligibility_v1")["storage"] as? [String: Any])
    }

    func testStoredValues() throws {
        XCTAssertEqual(try storage()["keyPrefix"] as? String, eligibilityStoragePrefix)
        for c in try XCTUnwrap(storage()["read"] as? [[String: Any]]) {
            XCTAssertEqual(storedEligibility(c["value"] as? String), c["expect"] as? Bool, "\(c)")
        }
    }

    func testStoresEachAnswer() async throws {
        for c in try XCTUnwrap(storage()["write"] as? [[String: Any]]) {
            await BiskyEligibility.clear()
            let memory = MemoryEligibilityStorage()
            let enabled = try XCTUnwrap(c["enabled"] as? Bool)
            _ = await BiskyEligibility.isEnabled(
                organization: "suppy", shopperId: "customer-42", storage: memory,
                fetch: { _ in (200, #"{"enabled":\#(enabled)}"#) }
            )
            XCTAssertEqual(memory.string(forKey: storedKey), c["value"] as? String, "\(c)")
        }
    }

    func testAStoredAnswerStandsAfterARestart() async throws {
        let fallback = try Fixture.list("eligibility_v1", "fallback")
        for c in try XCTUnwrap(storage()["read"] as? [[String: Any]]) {
            // A new launch: nothing in memory, the value an earlier one stored.
            await BiskyEligibility.clear()
            let value = c["value"] as? String
            let memory = MemoryEligibilityStorage(value.map { [storedKey: $0] } ?? [:])
            let previous = c["expect"] as? Bool
            let expected = fallback.first { ($0["previous"] as? Bool) == previous }?["expect"] as? Bool
            let enabled = await BiskyEligibility.isEnabled(
                organization: "suppy", shopperId: "customer-42", storage: memory, fetch: offline
            )
            XCTAssertEqual(enabled, expected, "\(c)")
        }
    }

    func testBiskysAnswerBeatsAStoredOne() async {
        let memory = MemoryEligibilityStorage([storedKey: "0"])
        let enabled = await BiskyEligibility.isEnabled(
            organization: "suppy", shopperId: "customer-42", storage: memory,
            fetch: { _ in (200, #"{"enabled":true}"#) }
        )
        XCTAssertTrue(enabled)
        XCTAssertEqual(memory.string(forKey: storedKey), "1")
    }

    /// Origin, path and the decoded query pairs, so encoding and order do not matter.
    private func parts(_ url: URL) -> [String] {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = (components?.queryItems ?? []).map { "\($0.name)=\($0.value ?? "")" }.sorted()
        return ["\(components?.scheme ?? "")://\(components?.host ?? "")\(components?.path ?? "")"] + query
    }

    func testURLs() throws {
        for c in try Fixture.list("eligibility_v1", "url") {
            let url = eligibilityURL(
                host: try XCTUnwrap(URL(string: c["host"] as? String ?? "")),
                organization: c["organization"] as? String ?? "",
                shopperId: c["shopperId"] as? String
            )
            if let expected = c["expect"] as? String {
                XCTAssertEqual(parts(try XCTUnwrap(url, "\(c)")), parts(try XCTUnwrap(URL(string: expected))), "\(c)")
            } else {
                XCTAssertNil(url, "\(c)")
            }
        }
    }

    func testResponses() throws {
        for c in try Fixture.list("eligibility_v1", "responses") {
            let status = c["status"] as? Int ?? 0
            let body = c["body"] as? String ?? ""
            XCTAssertEqual(parseEligibility(status: status, body: body), c["expect"] as? Bool, "\(c)")
        }
    }

    func testAnswersTheResponses() async throws {
        for c in try Fixture.list("eligibility_v1", "responses") {
            guard let expected = c["expect"] as? Bool else {
                continue
            }
            await BiskyEligibility.clear()
            let status = c["status"] as? Int ?? 0
            let body = c["body"] as? String ?? ""
            let enabled = await BiskyEligibility.isEnabled(
                organization: "suppy", shopperId: "customer-42", fetch: { _ in (status, body) }
            )
            XCTAssertEqual(enabled, expected, "\(c)")
        }
    }

    func testNoShopperIdIsShownWithoutARequest() async {
        let enabled = await BiskyEligibility.isEnabled(
            organization: "suppy", shopperId: "  ", fetch: { _ in
                XCTFail("asked")
                return (200, #"{"enabled":false}"#)
            }
        )
        XCTAssertTrue(enabled)
    }

    func testFallsBackToTheLastAnswer() async throws {
        for c in try Fixture.list("eligibility_v1", "fallback") {
            await BiskyEligibility.clear()
            await EligibilityStore.shared.setClock { Date() }
            await EligibilityStore.shared.setDefaultStorage(MemoryEligibilityStorage())
            if let previous = c["previous"] as? Bool {
                _ = await BiskyEligibility.isEnabled(
                    organization: "suppy", shopperId: "customer-42",
                    fetch: { _ in (200, #"{"enabled":\#(previous)}"#) }
                )
                let later = Date().addingTimeInterval(BiskyEligibility.cacheSeconds + 1)
                await EligibilityStore.shared.setClock { later }
            }
            let enabled = await BiskyEligibility.isEnabled(
                organization: "suppy", shopperId: "customer-42", fetch: offline
            )
            XCTAssertEqual(enabled, c["expect"] as? Bool, "\(c)")
        }
    }

    func testKeepsAnAnswerAndAsksTheHostGiven() async throws {
        let host = try XCTUnwrap(URL(string: "https://chat.suppy.app/"))
        let first = await BiskyEligibility.isEnabled(
            organization: "suppy", shopperId: "customer-42", host: host,
            fetch: { url in
                XCTAssertEqual(url.absoluteString, "https://chat.suppy.app/api/public/suppy/eligibility?shopper=customer-42")
                return (200, #"{"enabled":false,"group":"holdout"}"#)
            }
        )
        let again = await BiskyEligibility.isEnabled(
            organization: "suppy", shopperId: "customer-42", host: host,
            fetch: { _ in
                XCTFail("asked twice")
                return (200, #"{"enabled":true}"#)
            }
        )
        XCTAssertFalse(first)
        XCTAssertFalse(again)
        XCTAssertEqual(try Fixture.object("eligibility_v1")["cacheSeconds"] as? Double, BiskyEligibility.cacheSeconds)
    }

    func testTheRequestCarriesTheCallersTimeout() throws {
        let url = try XCTUnwrap(URL(string: "https://bisky.ai/api/public/suppy/eligibility?shopper=a"))
        XCTAssertEqual(BiskyEligibility.request(url, timeout: 8).timeoutInterval, 8)
        XCTAssertEqual(BiskyEligibility.request(url, timeout: 3).timeoutInterval, 3)
        XCTAssertEqual(BiskyEligibility.request(url, timeout: 3).value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testGivesUpAfterTheTimeout() async {
        let enabled = await BiskyEligibility.isEnabled(
            organization: "suppy", shopperId: "customer-42", timeout: 0.05,
            fetch: { _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return (200, #"{"enabled":false}"#)
            }
        )
        XCTAssertTrue(enabled)
    }
}
