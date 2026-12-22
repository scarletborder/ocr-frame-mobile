//
//  ExternalAccountRow.swift
//  「设置 → 外部账号」的单行：icon + 平台名称（左），登录状态 + 操作（右）。
//  未登录时整行可点，直接进入 OAuth 授权屏幕；已登录时右侧提供「注销」。
//

import SwiftUI

struct ExternalAccountRow: View {

    let iconName: String
    let platformName: String
    let isSignedIn: Bool
    let isBusy: Bool
    let onSignIn: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        if isSignedIn {
            HStack(spacing: 10) {
                icon
                Text(platformName)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("已登录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("注销", action: onSignOut)
                    .font(.callout.weight(.medium))
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("注销 \(platformName)")
            }
        } else {
            Button(action: onSignIn) {
                HStack(spacing: 10) {
                    icon
                    Text(platformName)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("未登录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("登录")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .accessibilityLabel("登录 \(platformName)")
        }
    }

    private var icon: some View {
        Image(iconName)
            .resizable()
            .scaledToFit()
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
    }
}
