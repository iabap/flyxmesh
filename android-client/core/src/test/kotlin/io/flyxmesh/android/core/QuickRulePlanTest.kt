package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class QuickRulePlanTest {
    @Test fun promotesOnlyFirstEffectiveRuleAndKeepsTarget() {
        val disabled = CustomRule("d", RuleType.DOMAIN, "shop.example.org", RuleAction.REJECT)
        val active = CustomRule("a", RuleType.DOMAIN, "shop.example.org", RuleAction.PROXY, true, "Pacific")
        val fallback = CustomRule("f", RuleType.DOMAIN_SUFFIX, "example.org", RuleAction.DIRECT, true)
        val rules = listOf(disabled, active, fallback)
        val plan = QuickRulePlan("Shop.Example.ORG.", false, rules)
        assertEquals(active, plan.existing)
        assertFalse(plan.unchanged(RuleAction.PROXY))
        assertEquals(listOf(active, disabled, fallback), plan.applying(rules, RuleAction.PROXY))
        val changed = plan.applying(rules, RuleAction.DIRECT)
        assertEquals(listOf("a", "d", "f"), changed.map { it.id })
        assertNull(changed.first().target)
        assertEquals(RuleAction.DIRECT, changed.first().action)
        assertTrue(runCatching { plan.applying(rules.dropLast(1), RuleAction.DIRECT) }.isFailure)
        val noChange = QuickRulePlan(active.value, false, changed)
        assertTrue(noChange.unchanged(RuleAction.DIRECT))
        assertSame(changed, noChange.applying(changed, RuleAction.DIRECT))
    }

    @Test fun suffixScopeCountsOnlyNestedEnabledDomains() {
        val rules = listOf(
            CustomRule("1", RuleType.DOMAIN, "example.org", RuleAction.DIRECT, true),
            CustomRule("2", RuleType.DOMAIN_SUFFIX, "api.example.org", RuleAction.PROXY, true),
            CustomRule("3", RuleType.DOMAIN, "notexample.org", RuleAction.PROXY, true),
            CustomRule("4", RuleType.DOMAIN, "cdn.example.org", RuleAction.DIRECT),
            CustomRule("5", RuleType.DOMAIN_KEYWORD, "a.example.org", RuleAction.REJECT, true)
        )
        val plan = QuickRulePlan("example.org", true, rules)
        assertNull(plan.existing)
        assertEquals(2, plan.overriddenCount)
        val updated = plan.applying(rules, RuleAction.REJECT)
        assertEquals(RuleType.DOMAIN_SUFFIX, updated.first().type)
        assertEquals(rules, updated.drop(1))
    }

    @Test fun singleAddressesAndInvalidTargets() {
        val old = CustomRule("ip", RuleType.IP_CIDR, "2001:0db8::1/128", RuleAction.PROXY)
        val v6 = QuickRulePlan("[2001:db8::1]", true, listOf(old))
        assertEquals(old, v6.existing)
        assertEquals(RuleType.IP_CIDR, v6.type)
        assertTrue(v6.value.endsWith("/128"))
        assertFalse(v6.unchanged(RuleAction.PROXY))
        val updated = v6.applying(listOf(old), RuleAction.PROXY)
        assertEquals("ip", updated.single().id)
        assertTrue(updated.single().enabled)
        assertEquals("192.0.2.7/32", QuickRulePlan("192.0.2.7", true, emptyList()).value)
        for (input in listOf("", "https://example.org/private", "192.0.2.0/24", "shop.example:443", "*.example.org")) {
            assertTrue(runCatching { QuickRulePlan(input, false, emptyList()) }.isFailure)
        }
    }
}
