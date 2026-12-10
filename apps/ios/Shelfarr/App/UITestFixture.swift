#if DEBUG
import Foundation
import ShelfarrCore

enum UITestFixture {
    static let argument = "-shelfarr-ui-test"
    static let resetArgument = "-shelfarr-ui-test-reset"

    private final class MemoryStore: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Data] = [:]
        func read(_ name: String) -> Data? { lock.withLock { values[name] } }
        func write(_ name: String, _ value: Data) { lock.withLock { values[name] = value } }
        func delete(_ name: String) { _ = lock.withLock { values.removeValue(forKey: name) } }
    }

    static func secretStore() -> SecretStore? {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains(argument) else { return nil }
        if process.arguments.contains(resetArgument) { reset() }
        let environment = process.environment
        let store = MemoryStore()
        guard let address = environment["SHELFARR_UITEST_SERVER"],
              case let .valid(server) = ServerAddress.parse(address, allowLocalHTTP: true),
              let token = environment["SHELFARR_UITEST_TOKEN"], !token.isEmpty,
              let userId = environment["SHELFARR_UITEST_USER_ID"]
        else { return store }
        let user = Me(id: userId, name: environment["SHELFARR_UITEST_USER_NAME"], username: nil)
        SessionManager(store: store).signIn(Session(server: server, user: user, accessToken: token))
        return store
    }

    static let comicPageDelaysKey = "SHELFARR_UITEST_COMIC_PAGE_DELAYS"

    static func comicPageDelays() -> [Int: TimeInterval] {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains(argument), let value = process.environment[comicPageDelaysKey] else { return [:] }
        var delays: [Int: TimeInterval] = [:]
        for pair in value.split(separator: ",") {
            let parts = pair.split(separator: ":")
            guard parts.count == 2, let page = Int(parts[0]), let seconds = TimeInterval(parts[1]), (0 ... 60).contains(seconds) else { continue }
            delays[page] = seconds
        }
        return delays
    }

    private static func reset() {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? manager.removeItem(at: support.appendingPathComponent("accounts", isDirectory: true))
        try? manager.removeItem(at: caches.appendingPathComponent("epub", isDirectory: true))
        try? manager.removeItem(at: manager.temporaryDirectory.appendingPathComponent("downloads", isDirectory: true))
        for key in PageLayoutKeys.all { UserDefaults.standard.removeObject(forKey: key) }
    }
}
#endif
