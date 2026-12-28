package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class PerAppSelectionTest {
    private val browser = DeviceApp("com.browser.dev", "星空浏览器")
    private val maps = DeviceApp("com.maps.system", "星空地图", system = true)
    private val self = "com.example.proxy"
    private val directory = AppDirectory(listOf(browser, maps, browser, DeviceApp(self, "VPN")), self)
    private val config = AppConfig(perAppMode = PerAppMode.INCLUDE, perAppPackages = listOf("org.missing", maps.packageName))
    private val before = PerAppSelection(config)

    @Test fun selectedIncludesMissingPackagesAndSearchDoesNotChangeEligibility() {
        val all = directory.filter(before.packages, "")
        assertEquals(listOf(browser), all[AppSection.USER])
        assertEquals(listOf(maps), all[AppSection.SYSTEM])
        assertEquals(config.perAppPackages, all[AppSection.SELECTED].map { it.packageName })
        val result = directory.filter(before.packages, "  MISSING   Org ")
        assertEquals(1, result.installedCount)
        assertEquals(setOf("org.missing"), result.unavailable)
        assertEquals("org.missing", result[AppSection.SELECTED].single().packageName)
        assertEquals(listOf(browser), directory.filter(before.packages, "星空 DEV")[AppSection.USER])
        assertTrue(directory.filter(before.packages, "地图 DEV")[AppSection.USER].isEmpty())
    }

    @Test fun onlyAbsentOrSelfCannotEnableAllowlist() {
        val invalid = before.toggle(maps.packageName).toggle(self)
        assertThrows(IllegalArgumentException::class.java) { invalid.applyTo(config, before, directory) }
        assertEquals(0, directory.filter(invalid.packages, "").installedCount)
        val present = invalid.toggle(browser.packageName)
        assertEquals(present, PerAppSelection(present.applyTo(config, before, directory)))
        val restored = AppDirectory(listOf(DeviceApp("org.missing", "恢复的应用")), self)
        assertEquals(1, restored.filter(invalid.packages, "").installedCount)
        assertEquals(invalid, PerAppSelection(invalid.applyTo(config, before, restored)))
    }

    @Test fun savesOnlyScopeAndChecksConcurrentEdits() {
        val next = before.copy(mode = PerAppMode.EXCLUDE, packages = setOf(browser.packageName))
        val updated = config.copy(autoFailover = true)
        assertEquals(updated.copy(perAppMode = next.mode, perAppPackages = next.packages.toList()), next.applyTo(updated, before, directory))
        assertThrows(IllegalArgumentException::class.java) { next.applyTo(config.copy(perAppPackages = emptyList()), before, directory) }
        assertThrows(IllegalArgumentException::class.java) { next.applyTo(config.copy(perAppMode = PerAppMode.OFF), before, directory) }
        assertTrue(next.changesRouting(before))
        assertFalse(before.toggle("org.missing").toggle("org.missing").changesRouting(before))
        val off = before.copy(mode = PerAppMode.OFF)
        assertFalse(off.toggle(browser.packageName).changesRouting(off))
    }
}
