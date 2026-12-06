package io.flyxmesh.android.core

import java.text.Normalizer
import java.util.Locale

object CountryFlag {
    private val flags = Regex("[\\x{1F1E6}-\\x{1F1FF}]{2}")
    private val isoCodes = Locale.getISOCountries().toSet()
    private val aliases = mapOf("usa" to "US", "uk" to "GB", "uae" to "AE")
    private data class Region(val code: String, val names: String, val phrases: String)
    private val regions = listOf(
        Region("HK", "香港", "hong kong|hongkong"),
        Region("SG", "新加坡|狮城|獅城", "singapore"),
        Region("US", "美国|美國|美西|美东|美東|洛杉矶|洛杉磯|圣何塞|聖何塞|硅谷|矽谷|西雅图|西雅圖|纽约|紐約|达拉斯|達拉斯|芝加哥|凤凰城|鳳凰城|迈阿密|波士顿|旧金山", "united states|america|los angeles|san jose|silicon valley|seattle|new york|dallas|chicago|phoenix|san francisco|miami|boston|atlanta|ashburn|fremont"),
        Region("JP", "日本|东京|東京|大阪|名古屋", "japan|tokyo|osaka|nagoya"),
        Region("TW", "台湾|台灣|臺灣|台北|臺北|高雄|新北", "taiwan|taipei|kaohsiung|new taipei"),
        Region("KR", "韩国|韓國|首尔|首爾|釜山", "south korea|korea|seoul|busan"),
        Region("GB", "英国|英國|伦敦|倫敦|曼彻斯特", "united kingdom|great britain|britain|england|london|manchester"),
        Region("DE", "德国|德國|法兰克福|法蘭克福|柏林", "germany|frankfurt|berlin|munich"),
        Region("FR", "法国|法國|巴黎|马赛", "france|paris|marseille"),
        Region("NL", "荷兰|荷蘭|阿姆斯特丹|鹿特丹", "netherlands|holland|amsterdam|rotterdam"),
        Region("CA", "加拿大|多伦多|多倫多|温哥华|溫哥華|蒙特利尔", "canada|toronto|vancouver|montreal"),
        Region("AU", "澳大利亚|澳大利亞|澳洲|悉尼|雪梨|墨尔本|墨爾本", "australia|sydney|melbourne|perth"),
        Region("ID", "印度尼西亚|印度尼西亞|印尼|雅加达|雅加達", "indonesia|jakarta"),
        Region("IN", "印度|孟买|孟買|新德里", "india|mumbai|bombay|new delhi|bengaluru"),
        Region("RU", "俄罗斯|俄羅斯|莫斯科|圣彼得堡", "russia|moscow|saint petersburg"),
        Region("TR", "土耳其|伊斯坦布尔|伊斯坦布爾", "turkey|turkiye|istanbul"),
        Region("AR", "阿根廷|布宜诺斯艾利斯", "argentina|buenos aires"),
        Region("BR", "巴西|圣保罗|聖保羅", "brazil|sao paulo|rio de janeiro"),
        Region("MY", "马来西亚|馬來西亞|吉隆坡", "malaysia|kuala lumpur"),
        Region("TH", "泰国|泰國|曼谷", "thailand|bangkok"),
        Region("VN", "越南|河内|胡志明", "vietnam|hanoi|ho chi minh"),
        Region("PH", "菲律宾|菲律賓|马尼拉", "philippines|manila"),
        Region("CH", "瑞士|苏黎世|蘇黎世|日内瓦", "switzerland|zurich|geneva"),
        Region("SE", "瑞典|斯德哥尔摩|斯德哥爾摩", "sweden|stockholm"),
        Region("FI", "芬兰|芬蘭|赫尔辛基|赫爾辛基", "finland|helsinki"),
        Region("PL", "波兰|波蘭|华沙", "poland|warsaw"),
        Region("IT", "意大利|義大利|米兰|米蘭|罗马", "italy|milan|rome"),
        Region("ES", "西班牙|马德里|巴塞罗那", "spain|madrid|barcelona"),
        Region("IE", "爱尔兰|愛爾蘭|都柏林", "ireland|dublin"),
        Region("AE", "阿联酋|阿聯酋|迪拜|杜拜|阿布扎比", "united arab emirates|dubai|abu dhabi"),
        Region("IL", "以色列|特拉维夫", "israel|tel aviv|jerusalem"),
        Region("ZA", "南非|约翰内斯堡|开普敦", "south africa|johannesburg|cape town"),
        Region("MO", "澳门|澳門", "macau|macao"),
        Region("CN", "中国|中國|大陆|大陸|北京|上海|广州|深圳|杭州", "china|beijing|shanghai|guangzhou|shenzhen|hangzhou"),
        Region("NZ", "新西兰|紐西蘭|奥克兰", "new zealand|auckland"),
        Region("PT", "葡萄牙|里斯本", "portugal|lisbon"),
        Region("BE", "比利时|布鲁塞尔", "belgium|brussels"),
        Region("MX", "墨西哥", "mexico"),
        Region("CL", "智利|圣地亚哥", "chile|santiago"),
        Region("NO", "挪威|奥斯陆", "norway|oslo"),
    )
    private val nodeCodes = regions.map { it.code }.toSet()

    fun flag(name: String): String {
        flags.find(name)?.let { return it.value }
        when (name.trim().uppercase()) {
            "DIRECT", "直连" -> return "🎯"
            "REJECT", "REJECT-DROP", "拒绝" -> return "🚫"
        }
        val lower = Normalizer.normalize(name.lowercase(), Normalizer.Form.NFD).replace(Regex("\\p{M}+"), "")
        val words = lower.split(Regex("[^a-z]+")).filter(String::isNotEmpty)
        val phrase = " ${words.joinToString(" ")} "
        for (region in regions) {
            if (region.names.split('|').any(lower::contains) || region.phrases.split('|').any { " $it " in phrase }) {
                return flagForCountryCode(region.code) ?: "🌐"
            }
        }
        for (word in words) {
            val code = aliases[word] ?: word.uppercase().takeIf { it in nodeCodes }
            flagForCountryCode(code.orEmpty())?.let { return it }
        }
        if (Regex("(?<![\\p{L}])港(?=原生|家宽|中转|专线|节点|[^\\p{L}]|$)").containsMatchIn(name)) return "🇭🇰"
        return "🌐"
    }

    fun flagForCountryCode(code: String): String? {
        val normalized = code.trim().uppercase().let { if (it == "UK") "GB" else it }
        if (normalized !in isoCodes) return null
        return buildString { normalized.forEach { appendCodePoint(0x1f1e6 + it.code - 'A'.code) } }
    }

    fun unflaggedName(name: String) = flags.replace(name, "").trim()

    fun labeledName(name: String): String {
        val symbol = flag(name)
        val label = unflaggedName(name)
        return if (label.isEmpty()) symbol else "$symbol $label"
    }
}
