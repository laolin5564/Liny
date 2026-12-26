import Foundation
import Security

struct DeviceRecord: Codable, Equatable {
    let token: String
    let pending: Submission?
    // Local navigation metadata. /send still receives only the preset ID and revision.
    var pendingTeamFlow: String? = nil
    var pendingAnswers: [QuestionReply]?
    // Older builds had a fixed relay. They carry a token but no address.
    var address: String?
}

protocol DeviceVault {
    func load() throws -> DeviceRecord?
    func save(_ record: DeviceRecord?) throws
}

struct KeychainVault: DeviceVault {
    var service = "cn.laolin.minicode.ios.link"
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "paired-mac",
        ]
    }

    func load() throws -> DeviceRecord? {
        var item: CFTypeRef?
        var options = query
        options[kSecReturnData as String] = true
        let status = SecItemCopyMatching(options as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
            let record = try? JSONDecoder().decode(DeviceRecord.self, from: data)
        else { throw LinkFailure.storage }
        return record
    }

    func save(_ record: DeviceRecord?) throws {
        guard let record else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkFailure.storage }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(record),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LinkFailure.storage }
    }
}
