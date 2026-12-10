//
//  TranslationSettingsView.swift
//  「翻译设置」二级页：只有一件事 —— 选翻译目标语言。
//
//  语言表按支持批次分三档（Hy-MT2 33 种 / 中文少数民族语言与方言 5 种 / Hy-MT3 新增 64 种），
//  与模型能力一一对应；这里只改提示词里的目标语言，不重装模型。
//  顶部搜索框按中文名、英文名与语言码实时筛选，档位为空时自动隐藏。
//

import Foundation
import SwiftUI

struct TranslationSettingsView: View {

    @EnvironmentObject private var store: ModelStore
    @State private var searchText = ""

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matches(_ language: TranslationLanguage) -> Bool {
        guard !query.isEmpty else { return true }
        return language.name.localizedCaseInsensitiveContains(query)
            || language.englishName.localizedCaseInsensitiveContains(query)
            || language.code.localizedCaseInsensitiveContains(query)
    }

    private func languages(in tier: TranslationLanguage.Tier) -> [TranslationLanguage] {
        TranslationLanguage.languages(in: tier).filter { matches($0) }
    }

    private var visibleTiers: [TranslationLanguage.Tier] {
        TranslationLanguage.Tier.allCases.filter { !languages(in: $0).isEmpty }
    }

    var body: some View {
        List {
            Section {
                TextField("搜索语言（中文 / 英文）", text: $searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            ForEach(visibleTiers) { tier in
                Section(tier.title) {
                    ForEach(languages(in: tier)) { language in
                        Button {
                            store.setTranslationTarget(language)
                        } label: {
                            row(language)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if visibleTiers.isEmpty {
                Section {
                    Text("没有匹配的语言，试试其它中文或英文名称。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
