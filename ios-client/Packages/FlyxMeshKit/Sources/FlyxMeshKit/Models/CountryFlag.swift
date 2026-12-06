import Foundation

public enum CountryFlag {
    public static func flag(for name: String) -> String {
        if let flag = name.first(where: isFlag) { return String(flag) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name.uppercased() {
        case "DIRECT", "直连": return "🎯"
        case "REJECT", "REJECT-DROP", "拒绝": return "🚫"
        default: break
        }

        let lower = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        // Treat non-ASCII text and punctuation as separators, but keep ASCII words intact.
        let words = lower.utf8.split { !(97...122).contains($0) }.map { String(decoding: $0, as: UTF8.self) }
        let phrase = " " + words.joined(separator: " ") + " "
        for region in regions {
            if region.names.contains(where: lower.contains) || region.phrases.contains(where: phrase.contains) {
                return flag(forCountryCode: region.code) ?? "🌐"
            }
        }
        for word in words {
            if let code = aliases[word] ?? (codes.contains(word.uppercased()) ? word : nil),
               let flag = flag(forCountryCode: code) { return flag }
        }
        // The one-character abbreviation is common in node tags, but also appears
        // in unrelated words such as 港口 and countries such as 鹿特丹港.
        if name.range(of: #"(?<![\p{L}])港(?=原生|家宽|中转|专线|节点|[^\p{L}]|$)"#, options: .regularExpression) != nil {
            return "🇭🇰"
        }
        return "🌐"
    }

    public static func flag(forCountryCode code: String) -> String? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count == 2,
              trimmed.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        let upper = trimmed.uppercased()
        let normalized = upper == "UK" ? "GB" : upper
        guard isoCodes.contains(normalized) else { return nil }
        return String(String.UnicodeScalarView(normalized.utf8.compactMap { Unicode.Scalar(0x1F1E6 + Int($0) - 65) }))
    }

    public static func displayName(strippingLeadingFlag name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, isFlag(first) else { return trimmed }
        return String(trimmed.drop(while: { isFlag($0) || $0.isWhitespace }))
    }

    /// Use when a view displays the flag in a separate element.
    public static func unflaggedName(_ name: String) -> String {
        name.filter { !isFlag($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func labeledName(_ name: String) -> String {
        let label = displayName(strippingLeadingFlag: name)
        let symbol = flag(for: name)
        if label.contains(symbol), name.contains(where: isFlag) { return label }
        return label.isEmpty ? symbol : "\(symbol) \(label)"
    }

    private static func isFlag(_ character: Character) -> Bool {
        character.unicodeScalars.count == 2 &&
            character.unicodeScalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
    }

    private struct Region {
        let code: String
        let names: [String]
        let phrases: [String]

        init(_ code: String, _ chinese: String, _ english: String) {
            self.code = code
            names = chinese.split(separator: "|").map(String.init)
            phrases = english.split(separator: "|").map { " \($0) " }
        }
    }

    private static let regions: [Region] = [
        .init("HK", "香港", "hong kong|hongkong"),
        .init("SG", "新加坡|狮城|獅城", "singapore"),
        .init("US", "美国|美國|美西|美东|美東|洛杉矶|洛杉磯|圣何塞|聖何塞|硅谷|矽谷|西雅图|西雅圖|纽约|紐約|达拉斯|達拉斯|芝加哥|凤凰城|鳳凰城|迈阿密|波士顿|旧金山",
              "united states|america|los angeles|san jose|silicon valley|seattle|new york|dallas|chicago|phoenix|san francisco|miami|boston|atlanta|ashburn|fremont"),
        .init("JP", "日本|东京|東京|大阪|名古屋", "japan|tokyo|osaka|nagoya"),
        .init("TW", "台湾|台灣|臺灣|台北|臺北|高雄|新北", "taiwan|taipei|kaohsiung|new taipei"),
        .init("KR", "韩国|韓國|首尔|首爾|釜山", "south korea|korea|seoul|busan"),
        .init("GB", "英国|英國|伦敦|倫敦|曼彻斯特", "united kingdom|great britain|britain|england|london|manchester"),
        .init("DE", "德国|德國|法兰克福|法蘭克福|柏林", "germany|frankfurt|berlin|munich"),
        .init("FR", "法国|法國|巴黎|马赛", "france|paris|marseille"),
        .init("NL", "荷兰|荷蘭|阿姆斯特丹|鹿特丹", "netherlands|holland|amsterdam|rotterdam"),
        .init("CA", "加拿大|多伦多|多倫多|温哥华|溫哥華|蒙特利尔", "canada|toronto|vancouver|montreal"),
        .init("AU", "澳大利亚|澳大利亞|澳洲|悉尼|雪梨|墨尔本|墨爾本", "australia|sydney|melbourne|perth"),
        .init("ID", "印度尼西亚|印度尼西亞|印尼|雅加达|雅加達", "indonesia|jakarta"),
        .init("IN", "印度|孟买|孟買|新德里", "india|mumbai|bombay|new delhi|bengaluru"),
        .init("RU", "俄罗斯|俄羅斯|莫斯科|圣彼得堡", "russia|moscow|saint petersburg"),
        .init("TR", "土耳其|伊斯坦布尔|伊斯坦布爾", "turkey|turkiye|istanbul"),
        .init("AR", "阿根廷|布宜诺斯艾利斯", "argentina|buenos aires"),
        .init("BR", "巴西|圣保罗|聖保羅", "brazil|sao paulo|rio de janeiro"),
        .init("MY", "马来西亚|馬來西亞|吉隆坡", "malaysia|kuala lumpur"),
        .init("TH", "泰国|泰國|曼谷", "thailand|bangkok"),
        .init("VN", "越南|河内|胡志明", "vietnam|hanoi|ho chi minh"),
        .init("PH", "菲律宾|菲律賓|马尼拉", "philippines|manila"),
        .init("CH", "瑞士|苏黎世|蘇黎世|日内瓦", "switzerland|zurich|geneva"),
        .init("SE", "瑞典|斯德哥尔摩|斯德哥爾摩", "sweden|stockholm"),
        .init("FI", "芬兰|芬蘭|赫尔辛基|赫爾辛基", "finland|helsinki"),
        .init("PL", "波兰|波蘭|华沙", "poland|warsaw"),
        .init("IT", "意大利|義大利|米兰|米蘭|罗马", "italy|milan|rome"),
        .init("ES", "西班牙|马德里|巴塞罗那", "spain|madrid|barcelona"),
        .init("IE", "爱尔兰|愛爾蘭|都柏林", "ireland|dublin"),
        .init("AE", "阿联酋|阿聯酋|迪拜|杜拜|阿布扎比", "united arab emirates|dubai|abu dhabi"),
        .init("IL", "以色列|特拉维夫", "israel|tel aviv|jerusalem"),
        .init("ZA", "南非|约翰内斯堡|开普敦", "south africa|johannesburg|cape town"),
        .init("MO", "澳门|澳門", "macau|macao"),
        .init("CN", "中国|中國|大陆|大陸|北京|上海|广州|深圳|杭州", "china|beijing|shanghai|guangzhou|shenzhen|hangzhou")
    ]

    private static let codes = Set(regions.map(\.code))
    private static let isoCodes = Set(Locale.Region.isoRegions.map(\.identifier))
    private static let aliases = ["usa": "US", "uk": "GB", "uae": "AE"]
}
