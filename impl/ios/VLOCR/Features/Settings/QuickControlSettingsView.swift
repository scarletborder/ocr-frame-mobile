//
//  QuickControlSettingsView.swift
//  设置 → 快速控制：两个入口。
//    1. 安装控制项（快捷指令）：iOS 不允许 App 直接把自己的控制项塞进控制中心，
//       也不做无法截屏的 ControlWidget；这里引导用快捷指令组合「截屏 + 一键屏幕翻译」，
//       再添加到控制中心 / 轻点背面。
//    2. 设置操作按钮：引导到系统「设置 → 操作按钮 → 快捷指令」。
//  系统设置无法由 App 直接改写，因此统一用 dialog 说明并跳转。
//

import SwiftUI
import UIKit

struct QuickControlSettingsView: View {

    private enum Guide: Identifiable {
        case controlCenter
        case actionButton

        var id: String {
            switch self {
            case .controlCenter: return "control-center"
            case .actionButton: return "action-button"
            }
        }

        var title: String {
            switch self {
            case .controlCenter: return "安装控制项（快捷指令）"
            case .actionButton: return "设置操作按钮"
            }
        }

        var message: String {
            switch self {
            case .controlCenter:
                return """
                系统不允许 App 直接把自己加入控制中心，且控制项本身无法截屏。请按下面步骤添加：
                1. 打开「快捷指令」，新建快捷指令；
                2. 先添加系统动作「截屏」；
                3. 再添加本 App 的动作「一键屏幕翻译」；
                4. 点开动作里的「截屏」参数，选择「快捷指令变量」（或上一动作的输出）并选中第 2 步的「截屏」结果——不要点「Choose / 选择文件」，那里是文件选择器；
                5. 在控制中心编辑页添加「运行快捷指令」控制项，选择刚创建的快捷指令（也可绑定到「轻点背面」）。

                是否打开「快捷指令」或系统设置继续？
                """
            case .actionButton:
                return """
                「操作按钮」只能由系统设置绑定到快捷指令，App 无法直接修改。请按下面步骤操作：
                1. 先在「快捷指令」里新建快捷指令：添加系统动作「截屏」，再添加本 App 动作「一键屏幕翻译」，点开「截屏」参数选择「快捷指令变量」并选中上一步「截屏」结果（不要点「Choose / 选择文件」）；
                2. 打开系统「设置 → 操作按钮」；
                3. 选择「快捷指令」；
                4. 选择刚创建的包含「截屏 + 一键屏幕翻译」的快捷指令。

                是否打开系统设置继续？
                """
            }
        }
    }

    @State private var guide: Guide?

    var body: some View {
        List {
            Section {
                row(title: "安装控制项（快捷指令）",
                    subtitle: "控制中心 / 轻点背面运行「截屏 + 一键屏幕翻译」",
                    systemImage: "square.stack.3d.up",
                    action: { guide = .controlCenter })
                row(title: "设置操作按钮",
                    subtitle: "设置 → 操作按钮 → 快捷指令",
                    systemImage: "button.programmable",
                    action: { guide = .actionButton })
            } header: {
                Text("快速控制")
            } footer: {
                Text("iOS 无法后台静默截屏，触发方式统一由快捷指令的「截屏」动作提供；本 App 不提供控制项 Widget。")
            }
        }
        .navigationTitle("快速控制")
        .navigationBarTitleDisplayMode(.inline)
        .alert(guide?.title ?? "", isPresented: Binding(get: { guide != nil }, set: { if !$0 { guide = nil } }),
               presenting: guide) { item in
            switch item {
            case .controlCenter:
                Button("打开快捷指令") {
                    guide = nil
                    open(urlString: "shortcuts://")
                }
                Button("打开设置") {
                    guide = nil
                    open(urlString: UIApplication.openSettingsURLString)
                }
                Button("取消", role: .cancel) { guide = nil }
            case .actionButton:
                Button("打开设置") {
                    guide = nil
                    open(urlString: UIApplication.openSettingsURLString)
                }
                Button("打开快捷指令") {
                    guide = nil
                    open(urlString: "shortcuts://")
                }
                Button("取消", role: .cancel) { guide = nil }
            }
        } message: { item in
            Text(item.message)
        }
    }

    private func row(title: String, subtitle: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(.tint)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func open(urlString: String) {
        guard let url = URL(string: urlString) else { return }
        UIApplication.shared.open(url)
    }
}

#Preview {
    NavigationStack {
        QuickControlSettingsView()
    }
}
