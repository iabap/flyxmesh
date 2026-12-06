package io.flyxmesh.android

import android.os.Build
import android.os.ParcelFileDescriptor
import io.flyxmesh.android.core.*
import io.flyxmesh.core.flyxmihomo.Flyxmihomo
import io.flyxmesh.core.flyxsingbox.Flyxsingbox
import io.flyxmesh.core.flyxxray.Flyxxray
import io.flyxmesh.core.libbox.*
import java.io.File
import java.util.UUID

object FlavorCoreBridge : CoreBridge {
    private var initialized = false

    override fun versions() = mapOf(
        ProxyEngine.HTTPS to "原生",
        ProxyEngine.MIHOMO to Flyxmihomo.version(),
        ProxyEngine.SINGBOX to Flyxsingbox.version(),
        ProxyEngine.XRAY to Flyxxray.version()
    )

    override fun start(service: FlyxVpnService, config: AppConfig): EngineSession = when (config.engine) {
        ProxyEngine.HTTPS -> NativeHttpsCore.startTunnel(service, config)
        ProxyEngine.MIHOMO -> startMihomo(service, config)
        ProxyEngine.SINGBOX -> startSingbox(service, config)
        ProxyEngine.XRAY -> startXray(service, config)
    }

    private fun startMihomo(service: FlyxVpnService, config: AppConfig): EngineSession {
        val home = File(service.filesDir, "mihomo").apply { mkdirs() }.absolutePath
        val port = config.settings.httpPort
        val controller = freePort()
        val secret = UUID.randomUUID().toString()
        var tun: ParcelFileDescriptor? = null
        var kernelStarted = false
        try {
            tun = service.openMihomoTun(config)
            val descriptor = ParcelFileDescriptor.dup(tun.fileDescriptor).detachFd()
            val compiled = try {
                MihomoConfigCompiler.compile(config, port, controller, secret, descriptor)
            } catch (error: Exception) {
                ParcelFileDescriptor.adoptFd(descriptor).close()
                throw error
            }
            try {
                Flyxmihomo.start(home, compiled.configuration)
                kernelStarted = true
            } catch (error: Exception) {
                runCatching { ParcelFileDescriptor.adoptFd(descriptor).close() }
                throw error
            }
            val api = readyClash(controller, secret, compiled)
            api.verifyMihomo(port, requiresTun = true)
            val ownedTun = tun
            return clashSession(port, "TUN", api) { try { Flyxmihomo.stop() } finally { ownedTun.close() } }
        } catch (error: Exception) {
            if (kernelStarted) Flyxmihomo.stop()
            tun?.close()
            if (Build.VERSION.SDK_INT < 29) throw error
            FlyxState.log("warn", "Mihomo TUN 不可用，切换 HTTP 代理")
        }
        val compiled = MihomoConfigCompiler.compile(config, port, controller, secret)
        Flyxmihomo.start(home, compiled.configuration)
        var httpTun: ParcelFileDescriptor? = null
        try {
            val api = readyClash(controller, secret, compiled)
            api.verifyMihomo(port, requiresTun = false)
            val descriptor = service.openHttpProxy(config, port)
            httpTun = descriptor
            return clashSession(port, "HTTP 代理", api) { try { Flyxmihomo.stop() } finally { descriptor.close() } }
        } catch (error: Exception) {
            Flyxmihomo.stop()
            httpTun?.close()
            throw error
        }
    }

    private fun startSingbox(service: FlyxVpnService, config: AppConfig): EngineSession {
        val controller = freePort()
        val secret = UUID.randomUUID().toString()
        val port = config.settings.httpPort
        val raw = FlyxState.singboxBody(config.activeFeedID).takeIf { config.activeProfiles.any { node -> node.source == "singbox" } }
        val compiled = SingboxConfigCompiler.compile(config, controller, secret, port, raw)
        if (!initialized) {
            val home = File(service.filesDir, "singbox").apply { mkdirs() }
            val working = File(home, "working").apply { mkdirs() }
            val temp = File(service.cacheDir, "singbox").apply { mkdirs() }
            Libbox.setup(SetupOptions().apply {
                basePath = home.absolutePath; workingPath = working.absolutePath; tempPath = temp.absolutePath
                fixAndroidStack = true
                logMaxLines = 300
                appVersion = BuildConfig.VERSION_NAME
                appMarketingVersion = BuildConfig.VERSION_NAME
            })
            initialized = true
        }
        val platform = SingboxPlatform(service, config)
        var server: CommandServer? = null
        try {
            val running = Libbox.newCommandServer(platform, platform)
            server = running
            running.start()
            running.startOrReloadService(compiled.configuration, OverrideOptions())
            val api = readyClash(controller, secret, compiled)
            return clashSession(port, "TUN", api) { stopSingbox(running, platform) }
        } catch (error: Exception) {
            stopSingbox(server, platform)
            throw error
        }
    }

    private fun stopSingbox(server: CommandServer?, platform: SingboxPlatform) {
        try {
            runCatching { server?.closeService() }
            server?.close()
        } finally {
            platform.close()
        }
    }

    private fun startXray(service: FlyxVpnService, config: AppConfig): EngineSession {
        service.requireHttpProxySupport()
        val port = config.settings.httpPort
        val compiled = XrayConfigCompiler.compile(config)
        check(config.mode == RoutingMode.DIRECT || compiled.proxyTags.isNotEmpty()) { "没有此内核支持的节点" }
        Flyxxray.start(compiled.configuration)
        val tunnel = try {
            service.openHttpProxy(config, port)
        } catch (error: Exception) {
            Flyxxray.stop()
            throw error
        }
        return object : EngineSession {
            override val port = config.settings.httpPort
            override val transport = "HTTP 代理"
            override fun telemetry(): EngineTelemetry {
                val counters = Flyxxray.readTraffic()
                return EngineTelemetry(TrafficTotals(counters.uploadedBytes, counters.downloadedBytes))
            }

            override fun close() { try { Flyxxray.stop() } finally { tunnel.close() } }
        }
    }

    private fun readyClash(controller: Int, secret: String, compiled: CompiledConfig): ClashClient {
        val client = ClashClient(controller, secret, compiled)
        repeat(12) {
            if (runCatching { client.telemetry() }.isSuccess) return client
            Thread.sleep(75)
        }
        error("本地 Clash 控制接口启动失败")
    }

    private fun clashSession(port: Int, transport: String, api: ClashClient, shutdown: () -> Unit) = object : EngineSession {
        override val port = port
        override val transport = transport
        override fun telemetry() = api.telemetry()
        override fun switch(group: String, member: String?) = api.switch(group, member)
        override fun delay(profile: ProxyProfile, url: String) = api.delay(profile, url)
        override fun close() = shutdown()
    }

    override fun delay(config: AppConfig, profile: ProxyProfile, url: String): Int = when (config.engine) {
        ProxyEngine.HTTPS -> diagnostic(config, profile) { port ->
            Diagnostics.probe(url, port).also { check(it.reachable) { "探测超时" } }.delay
        }
        ProxyEngine.MIHOMO -> {
            val compiled = diagnosticMihomo(config, profile)
            Flyxmihomo.testDelay(compiled.configuration, compiled.proxyTags.getValue(profile.id), url, 4500).toInt()
        }
        ProxyEngine.SINGBOX -> Flyxsingbox.testOutboundDelay(SingboxConfigCompiler.outboundJSON(profile), url, 4500).toInt()
        ProxyEngine.XRAY -> Flyxxray.testDelay(xrayDiagnostic(profile), url, 4500).toInt()
    }

    override fun <T> diagnostic(config: AppConfig, profile: ProxyProfile, block: (Int) -> T): T = when (config.engine) {
        ProxyEngine.HTTPS -> NativeHttpsCore.diagnostic(config, profile, block)
        ProxyEngine.MIHOMO -> {
            val compiled = diagnosticMihomo(config, profile)
            val session = Flyxmihomo.startEphemeralProxy(compiled.configuration, compiled.proxyTags.getValue(profile.id))
            try { block(session.port().toInt()) } finally { session.close() }
        }
        ProxyEngine.SINGBOX -> {
            val session = Flyxsingbox.startDiagnosticProxy("[${SingboxConfigCompiler.outboundJSON(profile)}]")
            try { block(session.port("proxy").toInt()) } finally { session.close() }
        }
        ProxyEngine.XRAY -> {
            val session = Flyxxray.startDiagnosticProxy(xrayDiagnostic(profile))
            try { block(session.port().toInt()) } finally { session.close() }
        }
    }

    private fun xrayDiagnostic(profile: ProxyProfile) = """{"outbounds":[${XrayConfigCompiler.outboundJSON(profile)}]}"""

    private fun diagnosticMihomo(config: AppConfig, profile: ProxyProfile) = MihomoConfigCompiler.compile(
        config.copy(activeFeedID = null, profiles = listOf(profile.copy(feed = "")), feeds = emptyList(), active = profile.id),
        localPort = 7890, controllerPort = 9090, secret = "diagnostics"
    )
}
