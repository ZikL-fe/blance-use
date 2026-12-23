import Foundation
import Security

enum KeychainStore {
    private static let service = "com.relaypulse.app.credentials"
    private static let s3CredentialsAccount = "s3.backup.credentials"
    private static let turnstileSolverKeyAccount = "remail.turnstileSolver.apiKey"

    private struct TurnstileSolverKeyPayload: Codable {
        let apiKey: String
    }

    static func save(_ credentials: StationSecretCredentials, for stationID: UUID) {
        saveCodable(credentials, forAccount: accountKey(for: stationID))
    }

    static func load(for stationID: UUID) -> StationSecretCredentials {
        loadCodable(StationSecretCredentials.self, forAccount: accountKey(for: stationID)) ?? StationSecretCredentials()
    }

    static func delete(for stationID: UUID) {
        deleteAccount(accountKey(for: stationID))
    }

    static func saveS3Credentials(_ credentials: S3Credentials) {
        saveCodable(credentials, forAccount: s3CredentialsAccount)
    }

    static func loadS3Credentials() -> S3Credentials {
        loadCodable(S3Credentials.self, forAccount: s3CredentialsAccount) ?? S3Credentials()
    }

    static func deleteS3Credentials() {
        deleteAccount(s3CredentialsAccount)
    }

    static func saveTurnstileSolverKey(_ apiKey: String) {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteAccount(turnstileSolverKeyAccount)
        } else {
            saveCodable(TurnstileSolverKeyPayload(apiKey: trimmed), forAccount: turnstileSolverKeyAccount)
        }
    }

    static func loadTurnstileSolverKey() -> String {
        loadCodable(TurnstileSolverKeyPayload.self, forAccount: turnstileSolverKeyAccount)?.apiKey ?? ""
    }

    private static func saveCodable<T: Encodable>(_ value: T, forAccount account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func loadCodable<T: Decodable>(_ type: T.Type, forAccount account: String) -> T? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            return nil
        }
        return decoded
    }

    private static func deleteAccount(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func accountKey(for stationID: UUID) -> String {
        "station.\(stationID.uuidString)"
    }
}
