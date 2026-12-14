enum TranslationTier {
  hyMT2('常用语言（Hy-MT2）'),
  minority('中文少数民族语言与方言'),
  hyMT3('其它语言（Hy-MT3）');

  const TranslationTier(this.title);
  final String title;
}

class TranslationLanguage {
  const TranslationLanguage(this.code, this.name, this.englishName, this.tier);
  final String code;
  final String name;
  final String englishName;
  final TranslationTier tier;

  double get outputTokenFactor => const {
        'zh', 'zh-TR', 'ja', 'ko', 'yue', 'bo', 'mn', 'mn-Cyrl', 'my', 'km', 'th',
      }.contains(code)
          ? 1.5
          : 1.0;

  static const fallbackCode = 'zh';

  static TranslationLanguage? byCode(String code) {
    for (final language in all) {
      if (language.code == code) return language;
    }
    return null;
  }

  static TranslationLanguage fallback() => byCode(fallbackCode) ?? all.first;

  static List<TranslationLanguage> inTier(TranslationTier tier) =>
      all.where((l) => l.tier == tier).toList(growable: false);

  static const all = <TranslationLanguage>[
    // Hy-MT2 · 33
    TranslationLanguage('zh', '中文', 'Chinese', TranslationTier.hyMT2),
    TranslationLanguage('en', '英语', 'English', TranslationTier.hyMT2),
    TranslationLanguage('fr', '法语', 'French', TranslationTier.hyMT2),
    TranslationLanguage('pt', '葡萄牙语', 'Portuguese', TranslationTier.hyMT2),
    TranslationLanguage('es', '西班牙语', 'Spanish', TranslationTier.hyMT2),
    TranslationLanguage('ja', '日语', 'Japanese', TranslationTier.hyMT2),
    TranslationLanguage('tr', '土耳其语', 'Turkish', TranslationTier.hyMT2),
    TranslationLanguage('ru', '俄语', 'Russian', TranslationTier.hyMT2),
    TranslationLanguage('ar', '阿拉伯语', 'Arabic', TranslationTier.hyMT2),
    TranslationLanguage('ko', '韩语', 'Korean', TranslationTier.hyMT2),
    TranslationLanguage('th', '泰语', 'Thai', TranslationTier.hyMT2),
    TranslationLanguage('it', '意大利语', 'Italian', TranslationTier.hyMT2),
    TranslationLanguage('de', '德语', 'German', TranslationTier.hyMT2),
    TranslationLanguage('vi', '越南语', 'Vietnamese', TranslationTier.hyMT2),
    TranslationLanguage('ms', '马来语', 'Malay', TranslationTier.hyMT2),
    TranslationLanguage('id', '印尼语', 'Indonesian', TranslationTier.hyMT2),
    TranslationLanguage('tl', '菲律宾语', 'Filipino', TranslationTier.hyMT2),
    TranslationLanguage('hi', '印地语', 'Hindi', TranslationTier.hyMT2),
    TranslationLanguage('zh-TR', '繁体中文', 'Traditional Chinese', TranslationTier.hyMT2),
    TranslationLanguage('pl', '波兰语', 'Polish', TranslationTier.hyMT2),
    TranslationLanguage('cs', '捷克语', 'Czech', TranslationTier.hyMT2),
    TranslationLanguage('nl', '荷兰语', 'Dutch', TranslationTier.hyMT2),
    TranslationLanguage('km', '高棉语', 'Khmer', TranslationTier.hyMT2),
    TranslationLanguage('my', '缅甸语', 'Burmese', TranslationTier.hyMT2),
    TranslationLanguage('fa', '波斯语', 'Persian', TranslationTier.hyMT2),
    TranslationLanguage('gu', '古吉拉特语', 'Gujarati', TranslationTier.hyMT2),
    TranslationLanguage('ur', '乌尔都语', 'Urdu', TranslationTier.hyMT2),
    TranslationLanguage('te', '泰卢固语', 'Telugu', TranslationTier.hyMT2),
    TranslationLanguage('mr', '马拉地语', 'Marathi', TranslationTier.hyMT2),
    TranslationLanguage('he', '希伯来语', 'Hebrew', TranslationTier.hyMT2),
    TranslationLanguage('bn', '孟加拉语', 'Bengali', TranslationTier.hyMT2),
    TranslationLanguage('ta', '泰米尔语', 'Tamil', TranslationTier.hyMT2),
    TranslationLanguage('uk', '乌克兰语', 'Ukrainian', TranslationTier.hyMT2),
    // 少数民族语言与方言 · 5
    TranslationLanguage('bo', '藏语', 'Tibetan', TranslationTier.minority),
    TranslationLanguage('mn', '传统蒙古语', 'Traditional Mongolian', TranslationTier.minority),
    TranslationLanguage('yue', '粤语', 'Cantonese', TranslationTier.minority),
    TranslationLanguage('kk', '阿拉伯字母哈萨克语', 'Arabic Kazakh', TranslationTier.minority),
    TranslationLanguage('ug', '维吾尔语', 'Uyghur', TranslationTier.minority),
    // Hy-MT3 · 64
    TranslationLanguage('el', '希腊语', 'Greek', TranslationTier.hyMT3),
    TranslationLanguage('cy', '威尔士语', 'Welsh', TranslationTier.hyMT3),
    TranslationLanguage('si', '僧伽罗语', 'Sinhala', TranslationTier.hyMT3),
    TranslationLanguage('ro', '罗马尼亚语', 'Romanian', TranslationTier.hyMT3),
    TranslationLanguage('ca', '加泰罗尼亚语', 'Catalan', TranslationTier.hyMT3),
    TranslationLanguage('pa', '旁遮普语', 'Punjabi', TranslationTier.hyMT3),
    TranslationLanguage('hu', '匈牙利语', 'Hungarian', TranslationTier.hyMT3),
    TranslationLanguage('gl', '加利西亚语', 'Galician', TranslationTier.hyMT3),
    TranslationLanguage('sd', '信德语', 'Sindhi', TranslationTier.hyMT3),
    TranslationLanguage('bg', '保加利亚语', 'Bulgarian', TranslationTier.hyMT3),
    TranslationLanguage('eu', '巴斯克语', 'Basque', TranslationTier.hyMT3),
    TranslationLanguage('as', '阿萨姆语', 'Assamese', TranslationTier.hyMT3),
    TranslationLanguage('sr', '塞尔维亚语', 'Serbian', TranslationTier.hyMT3),
    TranslationLanguage('af', '南非荷兰语', 'Afrikaans', TranslationTier.hyMT3),
    TranslationLanguage('or', '奥里亚语', 'Odia', TranslationTier.hyMT3),
    TranslationLanguage('hr', '克罗地亚语', 'Croatian', TranslationTier.hyMT3),
    TranslationLanguage('lb', '卢森堡语', 'Luxembourgish', TranslationTier.hyMT3),
    TranslationLanguage('kn', '卡纳达语', 'Kannada', TranslationTier.hyMT3),
    TranslationLanguage('sk', '斯洛伐克语', 'Slovak', TranslationTier.hyMT3),
    TranslationLanguage('mt', '马耳他语', 'Maltese', TranslationTier.hyMT3),
    TranslationLanguage('ml', '马拉雅拉姆语', 'Malayalam', TranslationTier.hyMT3),
    TranslationLanguage('sl', '斯洛文尼亚语', 'Slovenian', TranslationTier.hyMT3),
    TranslationLanguage('eo', '世界语', 'Esperanto', TranslationTier.hyMT3),
    TranslationLanguage('sa', '梵语', 'Sanskrit', TranslationTier.hyMT3),
    TranslationLanguage('sq', '阿尔巴尼亚语', 'Albanian', TranslationTier.hyMT3),
    TranslationLanguage('yi', '意第绪语', 'Yiddish', TranslationTier.hyMT3),
    TranslationLanguage('lo', '老挝语', 'Lao', TranslationTier.hyMT3),
    TranslationLanguage('mk', '马其顿语', 'Macedonian', TranslationTier.hyMT3),
    TranslationLanguage('hy', '亚美尼亚语', 'Armenian', TranslationTier.hyMT3),
    TranslationLanguage('jv', '爪哇语', 'Javanese', TranslationTier.hyMT3),
    TranslationLanguage('be', '白俄罗斯语', 'Belarusian', TranslationTier.hyMT3),
    TranslationLanguage('ka', '格鲁吉亚语', 'Georgian', TranslationTier.hyMT3),
    TranslationLanguage('su', '巽他语', 'Sundanese', TranslationTier.hyMT3),
    TranslationLanguage('lt', '立陶宛语', 'Lithuanian', TranslationTier.hyMT3),
    TranslationLanguage('az', '阿塞拜疆语', 'Azerbaijani', TranslationTier.hyMT3),
    TranslationLanguage('ceb', '宿务语', 'Cebuano', TranslationTier.hyMT3),
    TranslationLanguage('lv', '拉脱维亚语', 'Latvian', TranslationTier.hyMT3),
    TranslationLanguage('uz', '乌兹别克语', 'Uzbek', TranslationTier.hyMT3),
    TranslationLanguage('war', '瓦瑞语', 'Waray', TranslationTier.hyMT3),
    TranslationLanguage('et', '爱沙尼亚语', 'Estonian', TranslationTier.hyMT3),
    TranslationLanguage('ky', '吉尔吉斯语', 'Kyrgyz', TranslationTier.hyMT3),
    TranslationLanguage('sw', '斯瓦希里语', 'Swahili', TranslationTier.hyMT3),
    TranslationLanguage('fi', '芬兰语', 'Finnish', TranslationTier.hyMT3),
    TranslationLanguage('tk', '土库曼语', 'Turkmen', TranslationTier.hyMT3),
    TranslationLanguage('am', '阿姆哈拉语', 'Amharic', TranslationTier.hyMT3),
    TranslationLanguage('sv', '瑞典语', 'Swedish', TranslationTier.hyMT3),
    TranslationLanguage('tg', '塔吉克语', 'Tajik', TranslationTier.hyMT3),
    TranslationLanguage('so', '索马里语', 'Somali', TranslationTier.hyMT3),
    TranslationLanguage('da', '丹麦语', 'Danish', TranslationTier.hyMT3),
    TranslationLanguage('tt', '鞑靼语', 'Tatar', TranslationTier.hyMT3),
    TranslationLanguage('mg', '马达加斯加语', 'Malagasy', TranslationTier.hyMT3),
    TranslationLanguage('nb', '挪威语', 'Norwegian', TranslationTier.hyMT3),
    TranslationLanguage('ba', '巴什基尔语', 'Bashkir', TranslationTier.hyMT3),
    TranslationLanguage('ht', '海地克里奥尔语', 'Haitian Creole', TranslationTier.hyMT3),
    TranslationLanguage('nn', '新挪威语', 'Norwegian Nynorsk', TranslationTier.hyMT3),
    TranslationLanguage('ku', '库尔德语', 'Kurdish', TranslationTier.hyMT3),
    TranslationLanguage('kk-Cyrl', '西里尔哈萨克语', 'Cyrillic Kazakh', TranslationTier.hyMT3),
    TranslationLanguage('is', '冰岛语', 'Icelandic', TranslationTier.hyMT3),
    TranslationLanguage('ckb', '中库尔德语', 'Central Kurdish', TranslationTier.hyMT3),
    TranslationLanguage('mn-Cyrl', '西里尔蒙古语', 'Cyrillic Mongolian', TranslationTier.hyMT3),
    TranslationLanguage('ga', '爱尔兰语', 'Irish', TranslationTier.hyMT3),
    TranslationLanguage('ps', '普什图语', 'Pashto', TranslationTier.hyMT3),
    TranslationLanguage('gd', '苏格兰盖尔语', 'Scottish Gaelic', TranslationTier.hyMT3),
    TranslationLanguage('ne', '尼泊尔语', 'Nepali', TranslationTier.hyMT3),
  ];
}
