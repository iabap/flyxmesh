package io.flyxmesh.android.core

/** Android keeps package names in the configuration, even if an app is temporarily absent. */
data class DeviceApp(val packageName: String, val label: String, val system: Boolean = false)

enum class AppSection { USER, SYSTEM, SELECTED }

data class PerAppSelection(val mode: PerAppMode, val packages: Set<String>) {
    constructor(config: AppConfig) : this(config.perAppMode, config.perAppPackages.toSet())

    fun toggle(name: String) = copy(packages = if (name in packages) packages - name else packages + name)

    fun changesRouting(before: PerAppSelection): Boolean =
        mode != before.mode || (mode != PerAppMode.OFF && packages != before.packages)

    fun applyTo(current: AppConfig, expected: PerAppSelection, directory: AppDirectory): AppConfig {
        require(PerAppSelection(current) == expected) { "分应用设置已变化，请先载入最新设置" }
        require(mode != PerAppMode.INCLUDE || packages.any(directory::contains)) { "请至少选择一个已安装应用" }
        require(packages.size <= 10000) { "最多可选择 10000 个应用" }
        return current.copy(perAppMode = mode, perAppPackages = packages.toList())
    }
}

class AppDirectory(apps: List<DeviceApp>, ownPackage: String) {
    private val installed = apps.asSequence().filterNot { it.packageName == ownPackage }
        .distinctBy { it.packageName }.sortedWith(compareBy({ it.label.lowercase() }, { it.packageName })).toList()
    private val names = installed.mapTo(hashSetOf()) { it.packageName }

    fun contains(packageName: String) = packageName in names

    fun filter(selected: Set<String>, query: String): AppResults {
        val terms = query.split(Regex("\\s+")).filter { it.isNotBlank() }.distinct()
        fun matches(app: DeviceApp) = terms.all { app.label.contains(it, true) || app.packageName.contains(it, true) }
        val unavailable = selected - names
        val visible = if (terms.isEmpty()) installed else installed.filter(::matches)
        val (system, user) = visible.partition { it.system }
        // Keep missing entries visible only in the selection. Never remove them during a search or a refresh.
        val chosen = unavailable.map { DeviceApp(it, "暂不可用") }.filter(::matches) +
            visible.filter { it.packageName in selected }
        return AppResults(user, system, chosen, unavailable, selected.size - unavailable.size)
    }
}

class AppResults(
    private val user: List<DeviceApp>,
    private val system: List<DeviceApp>,
    private val chosen: List<DeviceApp>,
    val unavailable: Set<String>,
    val installedCount: Int
) {
    operator fun get(section: AppSection) = when (section) {
        AppSection.USER -> user
        AppSection.SYSTEM -> system
        AppSection.SELECTED -> chosen
    }
}
