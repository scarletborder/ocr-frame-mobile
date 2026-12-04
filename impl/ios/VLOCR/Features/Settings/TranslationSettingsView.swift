//
//  TranslationSettingsView.swift
//  「翻译设置」二级页：只有一件事 —— 选翻译目标语言。
//
//  语言表按支持批次分三档（Hy-MT2 33 种 / 中文少数民族语言与方言 5 种 / Hy-MT3 新增 64 种），
//  与模型能力一一对应；这里只改提示词里的目标语言，不重装模型。
//

import SwiftUI

struct TranslationSettingsView: View {

    @EnvironmentObject private var store: ModelStore

    var body: some View {
        List {
            ForEach(TranslationLanguage.Tier.allCases) { tier in
                Section(tier.title) {
                    ForEach(TranslationLanguage.languages(in: tier)) { language in
                        Button {
                            store.setTranslationTarget(language)
                        } label: {
                            row(language)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Text("当前：\(store.translationTargetLanguage.name)。切换语言后，回到项目详情重新开始翻译即可覆盖旧译文；识别结果不受影响。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("翻译设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ language: TranslationLanguage) -> some View {
        let selected = store.translationTargetCode == language.code
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(language.name)
                    .foregroundStyle(.primary)
                Text(language.englishName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if selected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#Preview {
    NavigationStack {
        TranslationSettingsView()
            .environmentObject(ModelStore())
    }
}
