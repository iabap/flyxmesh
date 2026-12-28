package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class RuleCheckTest {
    private val rules = listOf(
        CustomRule("off", RuleType.DOMAIN, "api.cloud.test", RuleAction.REJECT, false),
        CustomRule("suffix", RuleType.DOMAIN_SUFFIX, "Cloud.Test", RuleAction.PROXY, true),
        CustomRule("keyword", RuleType.DOMAIN_KEYWORD, "api", RuleAction.DIRECT, true),
        CustomRule("numbers", RuleType.DOMAIN_KEYWORD, "203", RuleAction.REJECT, true),
        CustomRule("range", RuleType.IP_CIDR, "203.0.113.0/24", RuleAction.DIRECT, true),
        CustomRule("v6", RuleType.IP_CIDR, "2001:db8::/32", RuleAction.PROXY, true),
        CustomRule("process", RuleType.PROCESS_NAME, "api.cloud.test", RuleAction.REJECT, true)
    )

    @Test fun orderAndFirstMatchAgreeWithRuleEngine() {
        val check = RuleCheck(" https://API.CLOUD.test.:443/v1?token=PRIVATE ", rules)
        assertEquals("api.cloud.test", check.host)
        assertEquals(listOf("off", "suffix", "keyword"), check.matches.map { it.rule.id })
        assertEquals(1, check.firstEnabled?.index)
        val engine = RuleEngine(AppConfig(customRules = rules))
        for ((host, winner) in listOf("API.Cloud.test" to "suffix", "203.0.113.127" to "range",
            "[2001:db8::203]" to "v6", "api.test" to "keyword")) {
            val sample = RuleCheck(host, rules)
            assertEquals(winner, sample.firstEnabled?.rule?.id)
            assertEquals(winner, engine.decision(sample.host).second.customID)
        }
        assertTrue(RuleCheck("fakecloud.test", rules).matches.isEmpty())
        assertTrue(RuleCheck("127.0.0.1", rules).local)
        assertTrue(RuleCheck("router.local", rules).local)
        assertNull(RuleCheck("api.cloud.test", rules.take(1)).firstEnabled)
    }

    @Test fun invalidTargetsNeverEchoSensitiveInput() {
        for (target in listOf("", "a b", "https://user:PRIVATE@example.test", "ftps://example.test/x", "[example.test]",
            "cloud.test/path?token=PRIVATE", "203.0.113.0/24", "1.999.0.1", "[::1", "[[::1]]")) {
            val error = assertThrows(IllegalArgumentException::class.java) { RuleCheck(target, rules) }
            assertFalse(error.message.orEmpty().contains("PRIVATE"))
        }
    }
}
