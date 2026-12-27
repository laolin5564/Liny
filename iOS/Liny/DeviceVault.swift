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
    // Older records only contain the unconfirmed request.
    var recentReceipts: [AcceptedTask]? = nil
    var rejectedTask: RejectedTask? = nil
    // Local version of each editor when a task or answer first entered the outbox.
    // Old records have no versions. Their receipts cannot clear a new editor.
    var pendingDraftRevisions: [String: UUID]? = nil
    // Only a fingerprint of the operation being answered, never the text of an approval.
    var pendingQuestionBases: [String: Data]? = nil
}

// The pairing may exist but be inaccessible during a locked cold launch.
enum DeviceVaultReadFailure: LocalizedError {
    case protectedDataUnavailable
    var errorDescription: String? { LinkFailure.storage.errorDescription }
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
        if status == errSecInteractionNotAllowed { throw DeviceVaultReadFailure.protectedDataUnavailable }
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
