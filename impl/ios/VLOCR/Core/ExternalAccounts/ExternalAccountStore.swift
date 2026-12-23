//
//  ExternalAccountStore.swift
//  「设置 → 外部账号」的状态源：登录状态、登录/注销、凭据恢复与自动 refresh。
//
//  - 登录成功：写 Keychain 后再切到「已登录」，避免内存状态与持久化不一致。
//  - 注销：只清除本机 Keychain 凭据，状态回到「未登录」。
//  - refresh：同一时刻只允许一个 refresh 请求（单飞），HF 轮换的新 refresh_token
//    必须覆盖保存；只有明确失效（invalid_grant / 400 / 401）才清除凭据，
//    网络错误保留凭据，等待下次重试。
//

import Combine
import Foundation

@MainActor
final class ExternalAccountStore: ObservableObject {

    static let shared = ExternalAccountStore()

    @Published private(set) var huggingFaceSignedIn = false
    @Published private(set) var huggingFaceBusy = false
    @Published var message: String?

    private let credentialStore: OAuthCredentialStoring
    private let client: HuggingFaceOAuthClient
    private var credential: OAuthCredential?
    private var refreshTask: Task<OAuthCredential, Error>?

    init(credentialStore: OAuthCredentialStoring = KeychainOAuthCredentialStore(),
         client: HuggingFaceOAuthClient? = nil) {
        self.credentialStore = credentialStore
        // @MainActor 类型的默认参数在非隔离上下文求值，不能直接调用主 actor 初始化器。
        self.client = client ?? HuggingFaceOAuthClient()
        restoreCredential()
    }

    private func restoreCredential() {
        do {
            credential = try credentialStore.load()
            huggingFaceSignedIn = credential != nil
            if credential != nil {
                VLOCRLogging.note("外部账号：HuggingFace 已从本机凭据恢复登录状态")
            }
        } catch {
            credential = nil
            huggingFaceSignedIn = false
            VLOCRLogging.note("外部账号：读取 HuggingFace 凭据失败，\(error.localizedDescription)",
                              level: .warn)
        }
    }

    func signInHuggingFace() async {
        guard !huggingFaceBusy else { return }
        huggingFaceBusy = true
        message = nil
        defer { huggingFaceBusy = false }

        do {
            let next = try await client.signIn()
            do {
                try credentialStore.save(next)
            } catch {
                message = error.localizedDescription
                VLOCRLogging.note("外部账号：保存 HuggingFace 凭据失败，\(error.localizedDescription)",
                                  level: .warn)
                return
            }
            credential = next
            huggingFaceSignedIn = true
            VLOCRLogging.note("外部账号：HuggingFace 登录成功")
        } catch HuggingFaceOAuthError.cancelled {
            VLOCRLogging.note("外部账号：HuggingFace 登录已取消")
        } catch {
            message = error.localizedDescription
            VLOCRLogging.note("外部账号：HuggingFace 登录失败，\(error.localizedDescription)",
                              level: .warn)
        }
    }

    func signOutHuggingFace() {
        guard !huggingFaceBusy else { return }
        do {
            try credentialStore.delete()
        } catch {
            message = error.localizedDescription
            VLOCRLogging.note("外部账号：清除 HuggingFace 凭据失败，\(error.localizedDescription)",
                              level: .warn)
            return
        }
        credential = nil
        huggingFaceSignedIn = false
        message = nil
        VLOCRLogging.note("外部账号：HuggingFace 已注销")
    }

    /// 设置页出现时调用：只有 access token 已过期才静默刷新。
    func refreshExpiredCredentialIfNeeded() async {
        guard let current = credential, current.isExpired() else { return }
        do {
            _ = try await refreshIfNeeded(current: current)
        } catch {
            // 错误已在 refreshIfNeeded 内记录；网络失败保留凭据等待重试。
        }
    }

    /// 供后续模型下载等调用方获取可用 access token；必要时自动 refresh。
    func validAccessToken() async throws -> String? {
        guard let current = credential else { return nil }
        if !current.isExpired() { return current.accessToken }
        let refreshed = try await refreshIfNeeded(current: current)
        return refreshed.accessToken
    }

    #if DEBUG
    /// DEBUG 构建验收用：长按外部账号行触发，Release 不提供入口。
    func debugForceRefresh() async {
        guard let current = credential else {
            message = "尚未登录 HuggingFace。"
            return
        }
        do {
            _ = try await refreshIfNeeded(current: current, force: true)
            message = "HuggingFace 凭据已刷新。"
        } catch {
            message = error.localizedDescription
        }
    }
    #endif

    private func refreshIfNeeded(current: OAuthCredential, force: Bool = false) async throws -> OAuthCredential {
        if !force, !current.isExpired() { return current }
        if let existing = refreshTask {
            return try await existing.value
        }
        let task = Task { try await self.performRefresh(current) }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let refreshed = try await task.value
            credential = refreshed
            huggingFaceSignedIn = true
            VLOCRLogging.note("外部账号：HuggingFace 凭据已刷新")
            return refreshed
        } catch let error as HuggingFaceOAuthError where error.isInvalidCredential {
            try? credentialStore.delete()
            credential = nil
            huggingFaceSignedIn = false
            message = error.localizedDescription
            VLOCRLogging.note("外部账号：HuggingFace 登录已过期，请重新登录", level: .warn)
            throw error
        } catch {
            VLOCRLogging.note("外部账号：HuggingFace 刷新失败，\(error.localizedDescription)",
                              level: .warn)
            throw error
        }
    }

    private func performRefresh(_ current: OAuthCredential) async throws -> OAuthCredential {
        let refreshed = try await client.refresh(credential: current)
        try credentialStore.save(refreshed)
        return refreshed
    }
}
