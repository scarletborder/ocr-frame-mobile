//
//  TranslationLanguage.swift
//  翻译目标语言目录（Hy-MT2 / Hy-MT3 支持的 102 种语言与方言）。
//
//  · `code`：语言缩写，只用于持久化与日志；
//  · `name`：中文名，界面上唯一展示给用户的名字；
//  · `englishName`：写进提示词（`Translate the following segment into {englishName}…`），
//    与 Hy-MT 官方用法一致 —— 翻译质量依赖这里的英文名，不能换成缩写。
//
//  语言表按支持批次分三档：Hy-MT2 首发 33 种、中文少数民族语言与方言 5 种、Hy-MT3 新增 64 种。
//  新增语言时只需在对应档位追加一行，选择器与提示词会自动跟上。
//

import Foundation

struct TranslationLanguage: Identifiable, Hashable, Sendable {

    /// 支持批次：决定选择器里的分组标题。
    enum Tier: String, CaseIterable, Identifiable, Sendable {
        case hyMT2
        case minority
        case hyMT3

        var id: String { rawValue }

        var title: String {
            switch self {
            case .hyMT2: return "常用语言（Hy-MT2）"
            case .minority: return "中文少数民族语言与方言"
            case .hyMT3: return "其它语言（Hy-MT3）"
            }
        }
    }

    let code: String
    let name: String
    let englishName: String
    let tier: Tier

    var id: String { code }

    /// 译文长度估算系数（相对原文的字符数）。
    ///
    /// CJK / 藏文 / 缅甸文这类「一字一 token」的目标语言，译文 token 数与**译文字符数**同阶，
    /// 而译文字符数通常少于原文字符数；拉丁 / 阿拉伯 / 婆罗米系按词切分，token 数明显少于字符数。
    /// 估算宁宽勿紧：C 侧会按剩余上下文夹紧，估少了反而会把长段落判成「超出长度上限」。
    var outputTokenFactor: Double {
        switch code {
        case "zh", "zh-TR", "ja", "ko", "yue", "bo", "mn", "mn-Cyrl", "my", "km", "th":
            return 1.5
        default:
            return 1.0
        }
    }
}

extension TranslationLanguage {

    /// 默认目标语言：中文（三语文献的母语读者场景）。
    static let fallbackCode = "zh"

    static let all: [TranslationLanguage] = hyMT2 + minority + hyMT3

    static func language(code: String) -> TranslationLanguage? {
        all.first { $0.code == code }
    }

    static func language(code: String, fallback: TranslationLanguage) -> TranslationLanguage {
        language(code: code) ?? fallback
    }

    static func languages(in tier: Tier) -> [TranslationLanguage] {
        all.filter { $0.tier == tier }
    }

    // MARK: - Hy-MT2（33 种）

    private static let hyMT2: [TranslationLanguage] = [
        .init(code: "zh", name: "中文", englishName: "Chinese", tier: .hyMT2),
        .init(code: "en", name: "英语", englishName: "English", tier: .hyMT2),
        .init(code: "fr", name: "法语", englishName: "French", tier: .hyMT2),
        .init(code: "pt", name: "葡萄牙语", englishName: "Portuguese", tier: .hyMT2),
        .init(code: "es", name: "西班牙语", englishName: "Spanish", tier: .hyMT2),
        .init(code: "ja", name: "日语", englishName: "Japanese", tier: .hyMT2),
        .init(code: "tr", name: "土耳其语", englishName: "Turkish", tier: .hyMT2),
        .init(code: "ru", name: "俄语", englishName: "Russian", tier: .hyMT2),
        .init(code: "ar", name: "阿拉伯语", englishName: "Arabic", tier: .hyMT2),
        .init(code: "ko", name: "韩语", englishName: "Korean", tier: .hyMT2),
        .init(code: "th", name: "泰语", englishName: "Thai", tier: .hyMT2),
        .init(code: "it", name: "意大利语", englishName: "Italian", tier: .hyMT2),
        .init(code: "de", name: "德语", englishName: "German", tier: .hyMT2),
        .init(code: "vi", name: "越南语", englishName: "Vietnamese", tier: .hyMT2),
        .init(code: "ms", name: "马来语", englishName: "Malay", tier: .hyMT2),
        .init(code: "id", name: "印尼语", englishName: "Indonesian", tier: .hyMT2),
        .init(code: "tl", name: "菲律宾语", englishName: "Filipino", tier: .hyMT2),
        .init(code: "hi", name: "印地语", englishName: "Hindi", tier: .hyMT2),
        .init(code: "zh-TR", name: "繁体中文", englishName: "Traditional Chinese", tier: .hyMT2),
        .init(code: "pl", name: "波兰语", englishName: "Polish", tier: .hyMT2),
        .init(code: "cs", name: "捷克语", englishName: "Czech", tier: .hyMT2),
        .init(code: "nl", name: "荷兰语", englishName: "Dutch", tier: .hyMT2),
        .init(code: "km", name: "高棉语", englishName: "Khmer", tier: .hyMT2),
        .init(code: "my", name: "缅甸语", englishName: "Burmese", tier: .hyMT2),
        .init(code: "fa", name: "波斯语", englishName: "Persian", tier: .hyMT2),
        .init(code: "gu", name: "古吉拉特语", englishName: "Gujarati", tier: .hyMT2),
        .init(code: "ur", name: "乌尔都语", englishName: "Urdu", tier: .hyMT2),
        .init(code: "te", name: "泰卢固语", englishName: "Telugu", tier: .hyMT2),
        .init(code: "mr", name: "马拉地语", englishName: "Marathi", tier: .hyMT2),
        .init(code: "he", name: "希伯来语", englishName: "Hebrew", tier: .hyMT2),
        .init(code: "bn", name: "孟加拉语", englishName: "Bengali", tier: .hyMT2),
        .init(code: "ta", name: "泰米尔语", englishName: "Tamil", tier: .hyMT2),
        .init(code: "uk", name: "乌克兰语", englishName: "Ukrainian", tier: .hyMT2),
    ]

    // MARK: - 中文少数民族语言与方言（5 种）

    private static let minority: [TranslationLanguage] = [
        .init(code: "bo", name: "藏语", englishName: "Tibetan", tier: .minority),
        .init(code: "mn", name: "传统蒙古语", englishName: "Traditional Mongolian", tier: .minority),
        .init(code: "yue", name: "粤语", englishName: "Cantonese", tier: .minority),
        .init(code: "kk", name: "阿拉伯字母哈萨克语", englishName: "Arabic Kazakh", tier: .minority),
        .init(code: "ug", name: "维吾尔语", englishName: "Uyghur", tier: .minority),
    ]

    // MARK: - Hy-MT3 新增（64 种）

    private static let hyMT3: [TranslationLanguage] = [
        .init(code: "el", name: "希腊语", englishName: "Greek", tier: .hyMT3),
        .init(code: "cy", name: "威尔士语", englishName: "Welsh", tier: .hyMT3),
        .init(code: "si", name: "僧伽罗语", englishName: "Sinhala", tier: .hyMT3),
        .init(code: "ro", name: "罗马尼亚语", englishName: "Romanian", tier: .hyMT3),
        .init(code: "ca", name: "加泰罗尼亚语", englishName: "Catalan", tier: .hyMT3),
        .init(code: "pa", name: "旁遮普语", englishName: "Punjabi", tier: .hyMT3),
        .init(code: "hu", name: "匈牙利语", englishName: "Hungarian", tier: .hyMT3),
        .init(code: "gl", name: "加利西亚语", englishName: "Galician", tier: .hyMT3),
        .init(code: "sd", name: "信德语", englishName: "Sindhi", tier: .hyMT3),
        .init(code: "bg", name: "保加利亚语", englishName: "Bulgarian", tier: .hyMT3),
        .init(code: "eu", name: "巴斯克语", englishName: "Basque", tier: .hyMT3),
        .init(code: "as", name: "阿萨姆语", englishName: "Assamese", tier: .hyMT3),
        .init(code: "sr", name: "塞尔维亚语", englishName: "Serbian", tier: .hyMT3),
        .init(code: "af", name: "南非荷兰语", englishName: "Afrikaans", tier: .hyMT3),
        .init(code: "or", name: "奥里亚语", englishName: "Odia", tier: .hyMT3),
        .init(code: "hr", name: "克罗地亚语", englishName: "Croatian", tier: .hyMT3),
        .init(code: "lb", name: "卢森堡语", englishName: "Luxembourgish", tier: .hyMT3),
        .init(code: "kn", name: "卡纳达语", englishName: "Kannada", tier: .hyMT3),
        .init(code: "sk", name: "斯洛伐克语", englishName: "Slovak", tier: .hyMT3),
        .init(code: "mt", name: "马耳他语", englishName: "Maltese", tier: .hyMT3),
        .init(code: "ml", name: "马拉雅拉姆语", englishName: "Malayalam", tier: .hyMT3),
        .init(code: "sl", name: "斯洛文尼亚语", englishName: "Slovenian", tier: .hyMT3),
        .init(code: "eo", name: "世界语", englishName: "Esperanto", tier: .hyMT3),
        .init(code: "sa", name: "梵语", englishName: "Sanskrit", tier: .hyMT3),
        .init(code: "sq", name: "阿尔巴尼亚语", englishName: "Albanian", tier: .hyMT3),
        .init(code: "yi", name: "意第绪语", englishName: "Yiddish", tier: .hyMT3),
        .init(code: "lo", name: "老挝语", englishName: "Lao", tier: .hyMT3),
        .init(code: "mk", name: "马其顿语", englishName: "Macedonian", tier: .hyMT3),
        .init(code: "hy", name: "亚美尼亚语", englishName: "Armenian", tier: .hyMT3),
        .init(code: "jv", name: "爪哇语", englishName: "Javanese", tier: .hyMT3),
        .init(code: "be", name: "白俄罗斯语", englishName: "Belarusian", tier: .hyMT3),
        .init(code: "ka", name: "格鲁吉亚语", englishName: "Georgian", tier: .hyMT3),
        .init(code: "su", name: "巽他语", englishName: "Sundanese", tier: .hyMT3),
        .init(code: "lt", name: "立陶宛语", englishName: "Lithuanian", tier: .hyMT3),
        .init(code: "az", name: "阿塞拜疆语", englishName: "Azerbaijani", tier: .hyMT3),
        .init(code: "ceb", name: "宿务语", englishName: "Cebuano", tier: .hyMT3),
        .init(code: "lv", name: "拉脱维亚语", englishName: "Latvian", tier: .hyMT3),
        .init(code: "uz", name: "乌兹别克语", englishName: "Uzbek", tier: .hyMT3),
        .init(code: "war", name: "瓦瑞语", englishName: "Waray", tier: .hyMT3),
        .init(code: "et", name: "爱沙尼亚语", englishName: "Estonian", tier: .hyMT3),
        .init(code: "ky", name: "吉尔吉斯语", englishName: "Kyrgyz", tier: .hyMT3),
        .init(code: "sw", name: "斯瓦希里语", englishName: "Swahili", tier: .hyMT3),
        .init(code: "fi", name: "芬兰语", englishName: "Finnish", tier: .hyMT3),
        .init(code: "tk", name: "土库曼语", englishName: "Turkmen", tier: .hyMT3),
        .init(code: "am", name: "阿姆哈拉语", englishName: "Amharic", tier: .hyMT3),
        .init(code: "sv", name: "瑞典语", englishName: "Swedish", tier: .hyMT3),
        .init(code: "tg", name: "塔吉克语", englishName: "Tajik", tier: .hyMT3),
        .init(code: "so", name: "索马里语", englishName: "Somali", tier: .hyMT3),
        .init(code: "da", name: "丹麦语", englishName: "Danish", tier: .hyMT3),
        .init(code: "tt", name: "鞑靼语", englishName: "Tatar", tier: .hyMT3),
        .init(code: "mg", name: "马达加斯加语", englishName: "Malagasy", tier: .hyMT3),
        .init(code: "nb", name: "挪威语", englishName: "Norwegian", tier: .hyMT3),
        .init(code: "ba", name: "巴什基尔语", englishName: "Bashkir", tier: .hyMT3),
        .init(code: "ht", name: "海地克里奥尔语", englishName: "Haitian Creole", tier: .hyMT3),
        .init(code: "nn", name: "新挪威语", englishName: "Norwegian Nynorsk", tier: .hyMT3),
        .init(code: "ku", name: "库尔德语", englishName: "Kurdish", tier: .hyMT3),
        .init(code: "kk-Cyrl", name: "西里尔哈萨克语", englishName: "Cyrillic Kazakh", tier: .hyMT3),
        .init(code: "is", name: "冰岛语", englishName: "Icelandic", tier: .hyMT3),
        .init(code: "ckb", name: "中库尔德语", englishName: "Central Kurdish", tier: .hyMT3),
        .init(code: "mn-Cyrl", name: "西里尔蒙古语", englishName: "Cyrillic Mongolian", tier: .hyMT3),
        .init(code: "ga", name: "爱尔兰语", englishName: "Irish", tier: .hyMT3),
        .init(code: "ps", name: "普什图语", englishName: "Pashto", tier: .hyMT3),
        .init(code: "gd", name: "苏格兰盖尔语", englishName: "Scottish Gaelic", tier: .hyMT3),
        .init(code: "ne", name: "尼泊尔语", englishName: "Nepali", tier: .hyMT3),
    ]
}
