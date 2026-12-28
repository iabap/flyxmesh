package io.flyxmesh.android

import androidx.annotation.RequiresApi
import android.net.ConnectivityManager
import android.net.DnsResolver
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.core.libbox.*
import java.io.Closeable
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetSocketAddress
import java.net.NetworkInterface as JavaInterface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit

internal class SingboxPlatform(private val service: FlyxVpnService, private val config: AppConfig) :
    PlatformInterface, CommandServerHandler, Closeable {
    private val connectivity = service.getSystemService(ConnectivityManager::class.java)
    private var descriptor: ParcelFileDescriptor? = null
    @Volatile private var ownInterface = ""
    private var callback: ConnectivityManager.NetworkCallback? = null

    override fun openTun(options: TunOptions): Int {
        val builder = service.builderFor(config).setMtu(options.mtu.takeIf { it > 0 } ?: 1500)
        for (prefix in options.inet4Address.items() + options.inet6Address.items()) {
            builder.addAddress(prefix.address(), prefix.prefix())
        }
        if (options.autoRoute) {
            val routes = options.inet4RouteRange.items() + options.inet6RouteRange.items()
            if (routes.isEmpty()) {
                builder.addRoute("0.0.0.0", 0)
                builder.addRoute("::", 0)
            } else routes.forEach { builder.addRoute(it.address(), it.prefix()) }
        }
        options.dnsServerAddress.items().forEach { builder.addDnsServer(it) }
        val next = service.establish(builder)
        descriptor?.close()
        descriptor = next
        return next.fd // libbox duplicates this descriptor before taking ownership.
    }

    override fun usePlatformAutoDetectInterfaceControl() = true
    override fun autoDetectInterfaceControl(fd: Int) { check(service.protect(fd)) { "无法保护内核套接字" } }
    override fun underNetworkExtension() = false
    override fun includeAllNetworks() = false
    override fun registerMyInterface(name: String) { ownInterface = name }

    @Suppress("DEPRECATION")
    private fun physicalNetworks(): List<Network> = connectivity.allNetworks.filter { network ->
        connectivity.getNetworkCapabilities(network)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == true
    }

    private fun selectedNetwork(): Network? {
        val active = connectivity.activeNetwork
        if (active != null && connectivity.getNetworkCapabilities(active)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == true) {
            return active
        }
        return physicalNetworks().firstOrNull {
            connectivity.getNetworkCapabilities(it)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
        }
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        closeDefaultInterfaceMonitor(listener)
        fun notifyInterface() {
            val network = selectedNetwork()
            val properties = network?.let(connectivity::getLinkProperties)
            val name = properties?.interfaceName.orEmpty()
            val index = name.takeIf(String::isNotBlank)?.let { runCatching { JavaInterface.getByName(it)?.index }.getOrNull() } ?: -1
            val metered = network?.let(connectivity::getNetworkCapabilities)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == false
            listener.updateDefaultInterface(name, index, metered, false)
        }
        val monitor = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = notifyInterface()
            override fun onLost(network: Network) = notifyInterface()
            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) = notifyInterface()
            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) = notifyInterface()
        }
        connectivity.registerNetworkCallback(NetworkRequest.Builder().addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build(), monitor)
        callback = monitor
        notifyInterface()
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) { unregister() }

    private fun unregister() {
        callback?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
        callback = null
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        val interfaces = physicalNetworks().mapNotNull { network ->
            val link = connectivity.getLinkProperties(network) ?: return@mapNotNull null
            val capability = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
            val interfaceName = link.interfaceName?.takeUnless { it == ownInterface } ?: return@mapNotNull null
            val native = runCatching { JavaInterface.getByName(interfaceName) }.getOrNull() ?: return@mapNotNull null
            NetworkInterface().apply {
                name = interfaceName
                index = native.index
                mtu = native.mtu
                addresses = stringIterator(link.linkAddresses.map { it.toString() })
                dnsServer = stringIterator(link.dnsServers.mapNotNull { it.hostAddress })
                gateway = stringIterator(link.routes.filter { it.isDefaultRoute }.mapNotNull { it.gateway?.hostAddress })
                metered = !capability.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                type = when {
                    capability.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> Libbox.InterfaceTypeWIFI
                    capability.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> Libbox.InterfaceTypeCellular
                    capability.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> Libbox.InterfaceTypeEthernet
                    else -> Libbox.InterfaceTypeOther
                }
                flags = (if (native.isUp) OsConstants.IFF_UP or OsConstants.IFF_RUNNING else 0) or
                    (if (native.isLoopback) OsConstants.IFF_LOOPBACK else 0) or
                    (if (native.isPointToPoint) OsConstants.IFF_POINTOPOINT else 0) or
                    (if (native.supportsMulticast()) OsConstants.IFF_MULTICAST else 0)
            }
        }.distinctBy { it.index }.iterator()
        return object : NetworkInterfaceIterator {
            override fun hasNext() = interfaces.hasNext()
            override fun next() = interfaces.next()
        }
    }

    override fun localDNSTransport() = object : LocalDNSTransport {
        override fun raw() = Build.VERSION.SDK_INT >= 29
        override fun exchange(context: ExchangeContext, message: ByteArray) {
            if (Build.VERSION.SDK_INT >= 29) queryDns(context, selectedNetwork(), message) else context.errorCode(2)
        }

        override fun lookup(context: ExchangeContext, network: String, domain: String) {
            val current = selectedNetwork()
            val addresses = runCatching { current?.getAllByName(domain) ?: java.net.InetAddress.getAllByName(domain) }.getOrNull()
            if (addresses == null) { context.errorCode(3); return }
            val matches = addresses.filter { address ->
                (!network.endsWith('4') || address is Inet4Address) && (!network.endsWith('6') || address is Inet6Address)
            }.mapNotNull { it.hostAddress }
            context.success(matches.joinToString("\n"))
        }
    }

    @RequiresApi(29)
    private fun queryDns(context: ExchangeContext, network: Network?, message: ByteArray) {
        val completed = CountDownLatch(1)
        val cancel = CancellationSignal()
        var answer: ByteArray? = null
        var responseCode = 2
        context.onCancel { cancel.cancel(); completed.countDown() }
        DnsResolver.getInstance().rawQuery(network, message, DnsResolver.FLAG_EMPTY, Executor { it.run() }, cancel,
            object : DnsResolver.Callback<ByteArray> {
                override fun onAnswer(value: ByteArray, rcode: Int) {
                    answer = value
                    responseCode = rcode
                    completed.countDown()
                }

                override fun onError(error: DnsResolver.DnsException) { completed.countDown() }
            })
        if (!completed.await(5, TimeUnit.SECONDS)) cancel.cancel()
        val result = answer
        if (result != null && responseCode == 0) context.rawSuccess(result) else context.errorCode(responseCode)
    }

    override fun findConnectionOwner(ipProtocol: Int, sourceAddress: String, sourcePort: Int,
                                     destinationAddress: String, destinationPort: Int): ConnectionOwner {
        if (Build.VERSION.SDK_INT < 29) throw UnsupportedOperationException("Android connection owner")
        val uid = connectivity.getConnectionOwnerUid(ipProtocol, InetSocketAddress(sourceAddress, sourcePort),
            InetSocketAddress(destinationAddress, destinationPort))
        require(uid >= 0) { "未找到连接所属应用" }
        val names = service.packageManager.getPackagesForUid(uid).orEmpty().toList()
        return ConnectionOwner().apply {
            userId = uid
            setAndroidPackageNames(stringIterator(names))
        }
    }

    override fun clearDNSCache() = Unit
    override fun readWIFIState(): WIFIState? = null
    override fun startNeighborMonitor(listener: NeighborUpdateListener) = Unit
    override fun closeNeighborMonitor(listener: NeighborUpdateListener) = Unit
    override fun sendNotification(notification: io.flyxmesh.core.libbox.Notification) {
        FlyxState.log("info", notification.title.orEmpty())
    }
    override fun cancelNotification(identifier: String, typeID: Int) = Unit
    override fun tailscaleHostname() = "flyxmesh-android"
    override fun usePlatformBridge() = false
    override fun createBridge(options: BridgeOptions): BridgeSession = unsupported()
    override fun usePlatformShell() = false
    override fun checkPlatformShell() { unsupported() }
    override fun lookupSFTPServer(): String = unsupported()
    override fun lookupUser(name: String): PlatformUser = unsupported()
    override fun readSystemSSHHostKey(): String = unsupported()
    override fun openShellSession(user: PlatformUser, shell: String, environment: StringIterator, directory: String,
                                  width: Int, height: Int): ShellSession = unsupported()
    override fun connectSSHAgent(): Int = unsupported()
    override fun getSystemProxyStatus() = SystemProxyStatus()
    override fun setSystemProxyEnabled(enabled: Boolean) = Unit
    override fun serviceReload() = Unit
    override fun serviceStop() { FlyxVpnService.stop(service) }
    override fun triggerNativeCrash() { unsupported() }
    override fun writeDebugMessage(message: String) { FlyxState.log("debug", message) }

    override fun close() {
        unregister()
        descriptor?.close()
        descriptor = null
    }

    private fun unsupported(): Nothing = throw UnsupportedOperationException("Android platform operation")
    private fun RoutePrefixIterator?.items(): List<RoutePrefix> = buildList {
        if (this@items != null) while (this@items.hasNext()) add(this@items.next())
    }
    private fun StringIterator?.items(): List<String> = buildList {
        if (this@items != null) while (this@items.hasNext()) add(this@items.next())
    }
    private fun stringIterator(values: List<String>): StringIterator = object : StringIterator {
        private val iterator = values.iterator()
        override fun hasNext() = iterator.hasNext()
        override fun len() = values.size
        override fun next() = iterator.next()
    }
}
