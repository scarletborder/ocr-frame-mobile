//
//  OAuthCredentialStore.swift
//  外部账号凭据存储：HuggingFace token 只落 Keychain，不写 UserDefaults / 日志。
//
//  访问级别用 AfterFirstUnlockThisDeviceOnly：App 重启或后台唤醒后可读，
//  但不会随 iCloud / 备份迁移到其他设备。
//

import Foundation
import Security

protocol OAuthCredentialStoring {
    func load() throws -> OAuthCredential?
    func save(_ credential: OAuthCredential) throws
    func delete() throws
}

struct KeychainOAuthCredentialStore: OAuthCredentialStoring {

    private let service = "ai.ocrframe.vlocr.oauth"
    private let account = "huggingface"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load() throws -> OAuthCredential? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw HuggingFaceOAuthError.keychain("读取失败")
        }
        guard let data = result as? Data else { return nil }
        do {
            return try JSONDecoder().decode(OAuthCredential.self, from: data)
        } catch {
            throw HuggingFaceOAuthError.keychain("凭据格式无效")
        }
    }

    func save(_ credential: OAuthCredential) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credential)
        } catch {
            throw HuggingFaceOAuthError.keychain("凭据编码失败")
        }

        let query = baseQuery
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw HuggingFaceOAuthError.keychain("写入失败")
            }
        } else if updateStatus != errSecSuccess {
            throw HuggingFaceOAuthError.keychain("更新失败")
        }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HuggingFaceOAuthError.keychain("清除失败")
        }
    }
}
