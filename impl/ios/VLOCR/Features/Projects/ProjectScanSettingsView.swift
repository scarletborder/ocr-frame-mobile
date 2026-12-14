import SwiftUI

struct ProjectScanSettingsView: View {
    @EnvironmentObject private var library: ProjectLibrary
    @Environment(\.dismiss) private var dismiss

    let projectID: UUID
    @State private var settings = ProjectScanSettings()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("覆盖全局设置", isOn: $settings.enabled)
                } footer: {
                    Text("关闭时使用全局「模型预设」；开启后只覆盖本项目的三个跳过开关。")
                }
                Section("覆盖项") {
                    Toggle("跳过摩尔纹", isOn: $settings.skipMoire).disabled(!settings.enabled)
                    Toggle("跳过方向分类", isOn: $settings.skipOrientation).disabled(!settings.enabled)
                    Toggle("跳过曲面展平", isOn: $settings.skipUnwarp).disabled(!settings.enabled)
                }
            }
            .navigationTitle("识别设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { settings = library.project(projectID)?.scanSettings ?? ProjectScanSettings() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        _ = library.saveScanSettings(projectID, settings)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
