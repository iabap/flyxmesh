package io.flyxmesh.android.core

import io.flyxmesh.android.core.RuleDirectory.Filter
import org.junit.Assert.*
import org.junit.Test

class RuleDirectoryTest {
    private val custom = listOf(
        CustomRule("off", RuleType.DOMAIN_SUFFIX, "cloud.test", RuleAction.REJECT),
        CustomRule("first", RuleType.DOMAIN_SUFFIX, "*.Cloud.test", RuleAction.PROXY, true, "东京"),
        CustomRule("other", RuleType.DOMAIN, "cloud.test", RuleAction.DIRECT, true),
        CustomRule("next", RuleType.DOMAIN_SUFFIX, "cloud.test.", RuleAction.DIRECT, true)
    )
    private val rule = FeedRule(RuleType.DOMAIN_SUFFIX, "cloud.test", RuleAction.DIRECT)

    @Test fun placementIgnoresSelfAndPreservesIdentity() {
        val draft = custom[3].copy(action = RuleAction.REJECT)
        val plan = RulePlacement(custom, draft.id)
        assertEquals(3, plan.index)
        assertEquals(1, plan.equivalent(RuleType.DOMAIN_SUFFIX, "*.CLOUD.test."))
        assertNull(plan.equivalent(RuleType.DOMAIN_KEYWORD, "cloud.test"))
        assertNull(plan.equivalent(RuleType.IP_CIDR, "cloud.test"))
        assertEquals(3, RulePlacement(custom, "first").equivalent(RuleType.DOMAIN_SUFFIX, "cloud.test"))
        val pinned = RulePlacement.apply(custom, draft, true)
        assertEquals(listOf("next", "off", "first", "other"), pinned.map { it.id })
        assertEquals(RuleAction.REJECT, pinned.first().action)
        assertEquals("cloud.test", pinned.first().value)
        assertEquals(custom.map { it.id }, RulePlacement.apply(custom, draft, false).map { it.id })
        assertThrows(IllegalArgumentException::class.java) { RulePlacement.apply(emptyList(), draft, true) }
        val fresh = draft.copy(id = "")
        assertEquals(custom.size, RulePlacement(custom, "").index)
        assertTrue(RulePlacement.apply(custom, fresh, false).last().id.isNotBlank())
        assertEquals(custom, RulePlacement.apply(custom, fresh, true).drop(1))
    }

    @Test fun malformedLegacyRulesRemainVisibleButCannotOverride() {
        val invalid = custom[1].copy(id = "bad", value = "not a host")
        val rules = listOf(invalid, invalid.copy(id = "old"))
        assertEquals(2, RuleDirectory(rules).rows.size)
        assertNull(RuleDirectory(rules).rows.last().overriddenBy)
        assertNull(RulePlacement(rules, "").equivalent(invalid.type, invalid.value))
    }

    @Test fun priorityAndCountsAreComputedBeforeFiltering() {
        val index = RuleDirectory(custom)
        assertEquals(1, index.select("东京　SUFFIX 代理").rows.single().index)
        val filtered = index.select("cloud 直连", Filter.OVERRIDDEN)
        assertEquals(3, filtered.rows.single().index)
        assertEquals(1, filtered.rows.single().overriddenBy)
        assertEquals(mapOf(Filter.ALL to 2, Filter.DIRECT to 2, Filter.OVERRIDDEN to 1), filtered.counts)
        assertEquals("off", index.select(filter = Filter.DISABLED).rows.single().id)
        assertEquals(listOf("first", "next"), index.select("域名后缀").rows.filter { it.enabled }.map { it.id })
        assertTrue(index.select("no match").rows.isEmpty())
    }

    @Test fun feedLookupIncludesHiddenPrecedenceAndExactMatches() {
        val index = RuleDirectory(custom, listOf(rule, rule.copy(type = RuleType.DOMAIN)), setOf(rule.signature()))
        val match = index.select(exact = ConnectionRule("DOMAIN-SUFFIX", "cloud.test")).rows.single()
        assertFalse(match.enabled)
        assertEquals("first", match.editableOverride?.id)
        assertEquals(1, match.overriddenBy)
        val inactive = RuleDirectory(custom.take(1), listOf(rule)).rows.single()
        assertEquals("off", inactive.editableOverride?.id)
        assertNull(inactive.overriddenBy)
    }

    @Test fun restoringAnOldGlobalSettingOnlyAffectsTheVisibleSource() {
        val a = SubscriptionFeed("a", "Alpha", rules = listOf(rule))
        val config = AppConfig(activeFeedID = "a", feeds = listOf(a, a.copy(id = "b")),
            disabledFeedRules = listOf("domain_suffix,*.Cloud.test."))
        assertTrue(config.enabledFeedRules().isEmpty())
        assertThrows(IllegalArgumentException::class.java) { config.withFeedRuleDisabled("b", rule, false) }
        val restored = config.withFeedRuleDisabled("a", rule, false)
        assertEquals(listOf(rule), restored.enabledFeedRules())
        assertTrue(restored.copy(activeFeedID = "b").enabledFeedRules().isEmpty())
        assertEquals(listOf(rule.signature()), restored.feeds[1].disabledFeedRules)
    }
}
