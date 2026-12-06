#if canImport(FlyxCore) || canImport(Libbox)
import FlyxMeshKit
import Foundation
#if canImport(FlyxCore)
import FlyxCore
#else
import Libbox
#endif
import Network
import NetworkExtension

/// Adapts the embedded core's TUN and path-monitor callbacks to Network Extension.
final class LibboxPlatform: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol, @unchecked Sendable {
    typealias SettingsHandler = (NEPacketTunnelNetworkSettings, @escaping @Sendable (Error?) -> Void) -> Void

    private let settingsHandler: SettingsHandler?
    private let stopHandler: (() -> Void)?
    private let reloadHandler: (() -> Void)?
    private let logs: LogStore
    private let lock = NSLock()
    private let pathQueue = DispatchQueue(label: "io.flyxmesh.libbox.path")
    private var monitor: NWPathMonitor?

    init(logs: LogStore, settings: SettingsHandler? = nil,
         stop: (() -> Void)? = nil, reload: (() -> Void)? = nil) {
        settingsHandler = settings
        stopHandler = stop
        reloadHandler = reload
        self.logs = logs
    }

    func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let options, let ret0_, let settingsHandler else {
            throw FlyxMeshError.unavailable("TUN 参数不可用。")
        }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: options.getMTU())

        let ipv4 = prefixes(options.getInet4Address())
        if !ipv4.isEmpty {
            let ipv4Settings = NEIPv4Settings(addresses: ipv4.map { $0.address() }, subnetMasks: ipv4.map { $0.mask() })
            if options.getAutoRoute() {
                let included = prefixes(options.getInet4RouteAddress())
                ipv4Settings.includedRoutes = included.isEmpty ? [.default()] : included.map {
                    NEIPv4Route(destinationAddress: $0.address(), subnetMask: $0.mask())
                }
                ipv4Settings.excludedRoutes = prefixes(options.getInet4RouteExcludeAddress()).map {
                    NEIPv4Route(destinationAddress: $0.address(), subnetMask: $0.mask())
                }
            }
            settings.ipv4Settings = ipv4Settings
        }

        let ipv6 = prefixes(options.getInet6Address())
        if !ipv6.isEmpty {
            let ipv6Settings = NEIPv6Settings(addresses: ipv6.map { $0.address() },
                                              networkPrefixLengths: ipv6.map { NSNumber(value: $0.prefix()) })
            if options.getAutoRoute() {
                let included = prefixes(options.getInet6RouteAddress())
                ipv6Settings.includedRoutes = included.isEmpty ? [.default()] : included.map {
                    NEIPv6Route(destinationAddress: $0.address(), networkPrefixLength: NSNumber(value: $0.prefix()))
                }
                ipv6Settings.excludedRoutes = prefixes(options.getInet6RouteExcludeAddress()).map {
                    NEIPv6Route(destinationAddress: $0.address(), networkPrefixLength: NSNumber(value: $0.prefix()))
                }
            }
            settings.ipv6Settings = ipv6Settings
        }

        if options.getAutoRoute(), options.getDNSMode()?.value != LibboxDNSModeDisabled {
            let servers = strings(try options.getDNSServerAddress())
            if !servers.isEmpty {
                let dns = NEDNSSettings(servers: servers)
                dns.matchDomains = [""]
                settings.dnsSettings = dns
            }
        }

        let result = NetworkSettingsResult()
        settingsHandler(settings) { error in result.complete(error) }
        try result.wait()

        let descriptor = LibboxGetTunnelFileDescriptor()
        guard descriptor >= 0 else { throw FlyxMeshError.unavailable("无法打开 iOS TUN 文件描述符。") }
        ret0_.pointee = descriptor
    }

    private func prefixes(_ iterator: LibboxRoutePrefixIteratorProtocol?) -> [LibboxRoutePrefix] {
        guard let iterator else { return [] }
        var result: [LibboxRoutePrefix] = []
        while iterator.hasNext(), let prefix = iterator.next() { result.append(prefix) }
        return result
    }

    private func strings(_ iterator: LibboxStringIteratorProtocol?) -> [String] {
        guard let iterator else { return [] }
        var result: [String] = []
        while iterator.hasNext() { result.append(iterator.next()) }
        return result
    }

    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else { return }
        let monitor = NWPathMonitor()
        lock.withLock {
            self.monitor?.cancel()
            self.monitor = monitor
        }
        let initial = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { path in
            let interface = path.status == .satisfied ? path.availableInterfaces.first : nil
            listener.updateDefaultInterface(interface?.name ?? "", interfaceIndex: interface.map { Int32($0.index) } ?? -1,
                                            isExpensive: path.isExpensive, isConstrained: path.isConstrained)
            initial.signal()
        }
        monitor.start(queue: pathQueue)
        guard initial.wait(timeout: .now() + 5) == .success else {
            try closeDefaultInterfaceMonitor(listener)
            throw FlyxMeshError.unavailable("无法获取默认网络接口。")
        }
    }

    func closeDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        lock.withLock {
            monitor?.cancel()
            monitor = nil
        }
    }

    func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        let path = lock.withLock { monitor?.currentPath }
        let interfaces = (path?.availableInterfaces ?? []).map { source in
            let interface = LibboxNetworkInterface()
            interface.name = source.name
            interface.index = Int32(source.index)
            switch source.type {
            case .wifi: interface.type = LibboxInterfaceTypeWIFI
            case .cellular: interface.type = LibboxInterfaceTypeCellular
            case .wiredEthernet: interface.type = LibboxInterfaceTypeEthernet
            default: interface.type = LibboxInterfaceTypeOther
            }
            return interface
        }
        return InterfaceIterator(interfaces)
    }

    func underNetworkExtension() -> Bool { settingsHandler != nil }
    func includeAllNetworks() -> Bool { false }
    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_ fd: Int32) throws {}
    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? { nil }
    func readWIFIState() -> LibboxWIFIState? { nil }
    func clearDNSCache() {}
    func registerMyInterface(_ name: String?) {}
    func send(_ notification: LibboxNotification?) throws {}
    func cancelNotification(_ identifier: String?, typeID: Int32) throws {}

    func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32,
                             destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner {
        throw unsupported
    }

    func startNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws { throw unsupported }
    func closeNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws {}
    func usePlatformShell() -> Bool { false }
    func checkPlatformShell() throws { throw unsupported }

    func openShellSession(_ user: LibboxPlatformUser?, command: String?, environ: (any LibboxStringIteratorProtocol)?,
                          term: String?, rows: Int32, cols: Int32) throws -> any LibboxShellSessionProtocol {
        throw unsupported
    }

    func lookupUser(_ username: String?) throws -> LibboxPlatformUser { throw unsupported }
    func lookupSFTPServer(_ error: NSErrorPointer) -> String { failLookup(error) }
    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String { failLookup(error) }
    func tailscaleHostname() -> String { "" }
    func usePlatformBridge() -> Bool { false }
    func createBridge(_ options: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol { throw unsupported }

    func serviceStop() throws { stopHandler?() }
    func serviceReload() throws { reloadHandler?() }
    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus { LibboxSystemProxyStatus() }
    func setSystemProxyEnabled(_ enabled: Bool) throws { if enabled { throw unsupported } }
    func connectSSHAgent(_ result: UnsafeMutablePointer<Int32>?) throws { throw unsupported }
    func triggerNativeCrash() throws { throw unsupported }

    func writeDebugMessage(_ message: String?) {
        if let message, !message.isEmpty { logs.log(.debug, message) }
    }

    private var unsupported: FlyxMeshError { .unavailable("iOS 隧道不支持此平台功能。") }

    private func failLookup(_ error: NSErrorPointer) -> String {
        error?.pointee = unsupported as NSError
        return ""
    }
}

private final class InterfaceIterator: NSObject, LibboxNetworkInterfaceIteratorProtocol {
    private let interfaces: [LibboxNetworkInterface]
    private var index = 0

    init(_ interfaces: [LibboxNetworkInterface]) { self.interfaces = interfaces }

    func hasNext() -> Bool { index < interfaces.count }

    func next() -> LibboxNetworkInterface? {
        guard hasNext() else { return nil }
        defer { index += 1 }
        return interfaces[index]
    }
}

private final class NetworkSettingsResult: @unchecked Sendable {
    private let signal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var error: Error?

    func complete(_ error: Error?) {
        lock.withLock { self.error = error }
        signal.signal()
    }

    func wait() throws {
        guard signal.wait(timeout: .now() + 15) == .success else {
            throw FlyxMeshError.unavailable("设置 iOS 隧道网络超时。")
        }
        if let error = lock.withLock({ self.error }) { throw error }
    }
}
#endif
