import Foundation
import Security
import CryptoKit

struct Enrollment: Codable {
    let peer: BandPeer
    let bandID: UUID
    let identity: BandInfo
    let secret: Data
    var clock: ClockSetting?
    var acceptHistory = false
}

struct ClockSetting: Codable {
    let instant: Date
    let zone: String
    let offset: Int
}

enum LocalIssue: Error { case keychain(OSStatus), unavailable }

@MainActor
enum LocalState {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.h59health.ios",
         kSecAttrAccount as String: "enrolment"]
    }

    static func load() throws -> Enrollment? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw LocalIssue.keychain(status) }
        return try JSONDecoder().decode(Enrollment.self, from: data)
    }

    static func save(_ enrollment: Enrollment) throws {
        let data = try JSONEncoder().encode(enrollment)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw LocalIssue.keychain(status) }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw LocalIssue.keychain(added) }
    }

    static func secret() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw LocalIssue.keychain(status) }
        return Data(bytes)
    }

    static func url(_ name: String) throws -> URL {
        var folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("H59Health", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        return folder.appendingPathComponent(name)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
