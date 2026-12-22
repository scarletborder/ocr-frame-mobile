//
//  HuggingFaceOAuth.swift
//  外部账号 · HuggingFace OAuth（Authorization Code + PKCE S256）。
//
//  公共客户端：不保存 client secret，授权码换取与 refresh 都只带 client_id。
//  授权页面用 ASWebAuthenticationSession 打开（系统授权 sheet，不内嵌 WebView），
//  回调地址与 HuggingFace 应用设置里的 Redirect URL 逐字一致：
//      vlocr://oauth/huggingface/callback
//
//  token 只在本文件与 ExternalAccountStore 之间流转，禁止写进日志。
//

import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

enum HuggingFaceOAuthConfig {
    static let clientID = "a48f71bf-dbb3-4722-9399-8851f32d6bf8"
    static let redirectURI = "vlocr://oauth/huggingface/callback"
    static let callbackScheme = "vlocr"
    static let scopes = ["openid", "profile", "gated-repos"]
    static let authorizeEndpoint = URL(string: "https://huggingface.co/oauth/authorize")!
    static let tokenEndpoint = URL(string: "https://huggingface.co/oauth/token")!
    static let userInfoEndpoint = URL(string: "https://huggingface.co/oauth/userinfo")!
}

/// 本地持久化的 HuggingFace 凭据（JSON 存入 Keychain）。
struct OAuthCredential: Codable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date
    let tokenType: String
    let scope: String?
    let username: String?

    /// 预留 refresh 提前量：快过期时也视为需要刷新。
    func isExpired(now: Date = Date(), leeway: TimeInterval = 60) -> Bool {
        expiresAt.timeIntervalSince(now) <= leeway
    }
}

enum HuggingFaceOAuthError: LocalizedError {
    case cancelled
    case cannotStart
    case stateMismatch
    case missingCode
    case authorizationDenied
    case loginFailed(String)
    case refreshFailed(String, invalidCredential: Bool)
    case keychain(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "已取消登录。"
        case .cannotStart:
            return "无法打开 HuggingFace 登录页面，请重试。"
        case .stateMismatch:
            return "登录校验失败，请重新登录。"
        case .missingCode:
            return "HuggingFace 未返回授权码，请重试。"
        case .authorizationDenied:
            return "HuggingFace 授权未完成，请重试。"
        case .loginFailed(let message), .refreshFailed(let message, _):
            return message
        case .keychain(let message):
            return "无法保存 HuggingFace 凭据：\(message)"
        }
    }

    var isInvalidCredential: Bool {
        if case .refreshFailed(_, let invalid) = self { return invalid }
        return false
    }
}

private struct OAuthTokenRequestError: Error {
    let status: Int
    let code: String?
    let message: String

    var isInvalidGrant: Bool {
        status == 400 || status == 401 || code == "invalid_grant"
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let tokenType: String?
    let expiresIn: Int?
    let refreshToken: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
    }
}

private struct TokenErrorResponse: Decodable {
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

/// PKCE 工具：verifier / state 用系统安全随机数，challenge = BASE64URL(SHA256(verifier))。
enum OAuthPKCE {
    static func generateCodeVerifier() -> String {
        randomURLSafeString(byteCount: 32)
    }

    static func generateState() -> String {
        randomURLSafeString(byteCount: 16)
    }

    static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255)
            }
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
private final class WebAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow }) ?? ASPresentationAnchor()
    }
}

@MainActor
final class HuggingFaceOAuthClient {

    private let presentationContext = WebAuthPresentationContext()
    private var activeSession: ASWebAuthenticationSession?

    func signIn() async throws -> OAuthCredential {
        let verifier = OAuthPKCE.generateCodeVerifier()
        let state = OAuthPKCE.generateState()

        guard var components = URLComponents(url: HuggingFaceOAuthConfig.authorizeEndpoint,
                                            resolvingAgainstBaseURL: false) else {
            throw HuggingFaceOAuthError.cannotStart
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: HuggingFaceOAuthConfig.clientID),
            URLQueryItem(name: "redirect_uri", value: HuggingFaceOAuthConfig.redirectURI),
            URLQueryItem(name: "scope", value: HuggingFaceOAuthConfig.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: OAuthPKCE.codeChallenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let authURL = components.url else {
            throw HuggingFaceOAuthError.cannotStart
        }

        let callbackURL = try await startWebAuthentication(url: authURL)
        let code = try parseCallback(callbackURL, expectedState: state)

        let response: TokenResponse
        do {
            response = try await requestToken([
                "grant_type": "authorization_code",
                "client_id": HuggingFaceOAuthConfig.clientID,
                "code": code,
                "redirect_uri": HuggingFaceOAuthConfig.redirectURI,
                "code_verifier": verifier,
            ])
        } catch let error as OAuthTokenRequestError {
            if error.status == 0 {
                throw HuggingFaceOAuthError.loginFailed("无法连接 HuggingFace，请检查网络后重试。")
            }
            throw HuggingFaceOAuthError.loginFailed("HuggingFace 登录失败，请重试。")
        }

        let username = await fetchUsername(accessToken: response.accessToken)
        return makeCredential(from: response, fallbackRefreshToken: nil, username: username)
    }

    /// refresh_token 换取新凭据。HF 会同时轮换 refresh_token，调用方必须覆盖保存。
    func refresh(credential: OAuthCredential) async throws -> OAuthCredential {
        guard let refreshToken = credential.refreshToken, !refreshToken.isEmpty else {
            throw HuggingFaceOAuthError.refreshFailed("HuggingFace 登录已过期，请重新登录。",
                                                      invalidCredential: true)
        }
        do {
            let response = try await requestToken([
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": HuggingFaceOAuthConfig.clientID,
            ])
            return makeCredential(from: response,
                                  fallbackRefreshToken: refreshToken,
                                  username: credential.username)
        } catch let error as OAuthTokenRequestError {
            if error.status == 0 {
                throw HuggingFaceOAuthError.refreshFailed("无法连接 HuggingFace，请检查网络后重试。",
                                                          invalidCredential: false)
            }
            if error.isInvalidGrant {
                throw HuggingFaceOAuthError.refreshFailed("HuggingFace 登录已过期，请重新登录。",
                                                          invalidCredential: true)
            }
            throw HuggingFaceOAuthError.refreshFailed("HuggingFace 凭据刷新失败，请稍后重试。",
                                                      invalidCredential: false)
        }
    }

    // MARK: - 授权页面与回调

    private func startWebAuthentication(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: HuggingFaceOAuthConfig.callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.activeSession = nil
                    if let error = error as? ASWebAuthenticationSessionError,
                       error.code == .canceledLogin {
                        continuation.resume(throwing: HuggingFaceOAuthError.cancelled)
                    } else if let error {
                        continuation.resume(
                            throwing: HuggingFaceOAuthError.loginFailed(
                                "无法完成 HuggingFace 登录：\(error.localizedDescription)"
                            )
                        )
                    } else if let callbackURL {
                        continuation.resume(returning: callbackURL)
                    } else {
                        continuation.resume(throwing: HuggingFaceOAuthError.missingCode)
                    }
                }
            }
            session.presentationContextProvider = presentationContext
            session.prefersEphemeralWebBrowserSession = false
            activeSession = session
            if !session.start() {
                activeSession = nil
                continuation.resume(throwing: HuggingFaceOAuthError.cannotStart)
            }
        }
    }

    private func parseCallback(_ url: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw HuggingFaceOAuthError.missingCode
        }
        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { params[item.name] = value }
        }
        if let error = params["error"], !error.isEmpty {
            if error == "access_denied" {
                throw HuggingFaceOAuthError.cancelled
            }
            throw HuggingFaceOAuthError.authorizationDenied
        }
        guard params["state"] == expectedState else {
            throw HuggingFaceOAuthError.stateMismatch
        }
        guard let code = params["code"], !code.isEmpty else {
            throw HuggingFaceOAuthError.missingCode
        }
        return code
    }

    // MARK: - Token 请求

    private func requestToken(_ params: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: HuggingFaceOAuthConfig.tokenEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formURLEncoded(params).utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw OAuthTokenRequestError(status: 0, code: nil, message: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OAuthTokenRequestError(status: 0, code: nil, message: "invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let payload = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
            throw OAuthTokenRequestError(
                status: http.statusCode,
                code: payload?.error,
                message: payload?.errorDescription ?? payload?.error ?? "HTTP \(http.statusCode)"
            )
        }
        do {
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            guard !decoded.accessToken.isEmpty else {
                throw OAuthTokenRequestError(status: http.statusCode, code: nil, message: "missing access_token")
            }
            return decoded
        } catch let error as OAuthTokenRequestError {
            throw error
        } catch {
            throw OAuthTokenRequestError(status: http.statusCode, code: nil, message: "decode failed")
        }
    }

    private func fetchUsername(accessToken: String) async -> String? {
        var request = URLRequest(url: HuggingFaceOAuthConfig.userInfoEndpoint)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return (object["preferred_username"] as? String) ?? (object["name"] as? String)
    }

    private func makeCredential(from response: TokenResponse,
                                fallbackRefreshToken: String?,
                                username: String?) -> OAuthCredential {
        let expiresIn = max(response.expiresIn ?? 28800, 1)
        return OAuthCredential(
            accessToken: response.accessToken,
            refreshToken: response.refreshToken ?? fallbackRefreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
            tokenType: response.tokenType ?? "Bearer",
            scope: response.scope,
            username: username
        )
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func formURLEncoded(_ params: [String: String]) -> String {
        params.keys.sorted().map { key in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: unreserved) ?? key
            let value = params[key] ?? ""
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
    }
}
