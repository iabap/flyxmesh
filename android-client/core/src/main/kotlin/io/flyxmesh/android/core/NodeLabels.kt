package io.flyxmesh.android.core

/** Number only duplicates, in source order. Keep routing names and IDs untouched. */
class NodeLabels(profiles: List<ProxyProfile>) {
    private val numbers = mutableMapOf<String, Int>()

    init {
        val last = hashMapOf<String, String>()
        for (node in profiles) {
            val previous = last.put(node.name, node.id) ?: continue
            if (previous == node.id) continue
            val number = numbers[previous] ?: 1
            numbers[previous] = number
            numbers[node.id] = number + 1
        }
    }

    operator fun get(id: String) = numbers[id]
    fun title(node: ProxyProfile) = numbers[node.id]?.let { "${node.name} #$it" } ?: node.name
}
