package io.flyxmesh.android

import io.flyxmesh.android.core.*

object FlavorCoreBridge : CoreBridge {
    override fun versions() = mapOf(ProxyEngine.HTTPS to "原生")
    override fun start(service: FlyxVpnService, config: AppConfig) = NativeHttpsCore.startTunnel(service, config)

    override fun delay(config: AppConfig, profile: ProxyProfile, url: String): Int =
        diagnostic(config, profile) { port ->
            Diagnostics.probe(url, port).also { check(it.reachable) { "HTTP ${it.status}" } }.delay
        }

    override fun <T> diagnostic(config: AppConfig, profile: ProxyProfile, block: (Int) -> T): T =
        NativeHttpsCore.diagnostic(config, profile, block)
}
