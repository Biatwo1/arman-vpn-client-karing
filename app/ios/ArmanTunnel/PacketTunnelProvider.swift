import Darwin
import Foundation
import Mobile
import Network
import NetworkExtension
import os

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let stateQueue = DispatchQueue(label: "com.arman.vpn.tunnel.state")
    private let ioQueue = DispatchQueue(label: "com.arman.vpn.tunnel.io")
    private let hevExitQueue = DispatchQueue(label: "com.arman.vpn.tunnel.hev-exit")
    private let store = SharedVPNStore.shared
    private let monitorQueue = DispatchQueue(label: "com.arman.vpn.tunnel.network")
    private let logger = Logger(subsystem: "com.arman.vpn", category: "tunnel")

    private var socketPair: [Int32] = [-1, -1]
    private var tunnelSource: DispatchSourceRead?
    private var pathMonitor: NWPathMonitor?
    private var healthTimer: DispatchSourceTimer?
    private var hevThread: Thread?
    private var hevFinished: DispatchSemaphore?
    private var hevToken: UUID?
    private var running = false
    private var failing = false
    private var pumpGeneration = 0
    private var lifecycleGeneration = 0
    private var coreStarted = false
    private var hevReturned = false
    private var hevExited = false
    private var coreToken = ""
    private var healthTicks = 0
    private var pathUpdateWorkItem: DispatchWorkItem?
    private var notReadyTicks = 0

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        logger.notice("Tunnel start requested")
        guard let configuration = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration,
            let dataDir = configuration["dataDir"] as? String,
            let coreToken = configuration["coreToken"] as? String,
            !dataDir.isEmpty,
            !coreToken.isEmpty
        else {
            finish(completionHandler, ArmanError.configuration("Missing tunnel configuration"))
            return
        }
        let lifecycle = stateQueue.sync { () -> Int in
            self.lifecycleGeneration += 1
            self.running = false
            self.failing = false
            self.coreToken = coreToken
            self.notReadyTicks = 0
            self.store.dashboardAddress = ""
            self.store.tunnelCoreOwner = "\(coreToken):\(getpid())"
            self.store.tunnelCoreToken = coreToken
            self.store.tunnelCorePID = getpid()
            return self.lifecycleGeneration
        }

        setNetworkSettings { [weak self] error in
            guard let self else {
                completionHandler(ArmanError.tunnel("The tunnel provider stopped"))
                return
            }
            guard self.isLifecycleCurrent(lifecycle) else {
                completionHandler(ArmanError.tunnel("The tunnel start was cancelled"))
                return
            }
            if let error {
                self.finish(completionHandler, error)
                return
            }
            self.startPipeline(
                dataDir: dataDir,
                startCore: true,
                lifecycle: lifecycle,
                completionHandler
            )
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        logger.notice("Tunnel stop requested: \(reason.rawValue)")
        stateQueue.sync {
            self.lifecycleGeneration += 1
            self.running = false
            self.pumpGeneration += 1
        }
        worker.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            self.shutdown(stopCore: true)
            self.store.dashboardAddress = ""
            self.store.lastError = ""
            self.store.phase = "disconnected"
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        logger.notice("Tunnel sleep requested; keeping packet engine running")
        completionHandler()
    }

    override func wake() {
        logger.notice("Tunnel wake requested")
        MobileRetryNow()
        MobileNetworkChanged(true)
        guard !isRunning else { return }
        guard let dataDir = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration?["dataDir"] as? String,
            !dataDir.isEmpty
        else {
            return
        }
        let lifecycle = stateQueue.sync { self.lifecycleGeneration }
        startPipeline(dataDir: dataDir, startCore: false, lifecycle: lifecycle) { _ in }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard messageData == Data("status".utf8) else {
            completionHandler?(nil)
            return
        }
        let address = MobileDashboardAddress()
        if !address.isEmpty {
            store.dashboardAddress = address
        }
        completionHandler?(Data(address.utf8))
    }

    private func setNetworkSettings(_ completion: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "172.19.0.1")
        settings.mtu = 1500

        let ipv4 = NEIPv4Settings(
            addresses: ["172.19.0.1"],
            subnetMasks: ["255.255.255.252"]
        )
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "0.0.0.0")]
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(
            addresses: ["fdfe:dcba:9876::1"],
            networkPrefixLengths: [126]
        )
        ipv6.includedRoutes = [NEIPv6Route(destinationAddress: "::", networkPrefixLength: 0)]
        ipv6.excludedRoutes = []
        settings.ipv6Settings = ipv6

        settings.dnsSettings = NEDNSSettings(servers: ["172.19.0.2"])
        settings.dnsSettings?.matchDomains = [""]
        setTunnelNetworkSettings(settings, completionHandler: completion)
    }

    private func startPipeline(
        dataDir: String,
        startCore: Bool,
        lifecycle: Int,
        _ completionHandler: @escaping (Error?) -> Void
    ) {
        worker.async { [weak self] in
            guard let self else {
                completionHandler(ArmanError.tunnel("The tunnel provider stopped"))
                return
            }
            guard self.isLifecycleCurrent(lifecycle) else {
                completionHandler(ArmanError.tunnel("The tunnel start was cancelled"))
                return
            }
            guard !self.isRunning else {
                completionHandler(nil)
                return
            }
            do {
                let hevDeadline = Date().addingTimeInterval(5)
                while self.stateQueue.sync(execute: { self.hevThread != nil }) {
                    guard self.isLifecycleCurrent(lifecycle) else {
                        throw ArmanError.tunnel("The tunnel start was cancelled")
                    }
                    guard Date() < hevDeadline else {
                        throw ArmanError.tunnel("The previous packet engine is still stopping")
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                if startCore || !self.coreStarted || !MobileRunning() {
                    if !MobileRunning() {
                        MobileConfigureTunnelMemory()
                        try MobileCore.start(dataDir: dataDir, on: true)
                    }
                    self.coreStarted = true
                }
                MobileSetOn(true)
                try self.waitForReady(dataDir: dataDir, lifecycle: lifecycle)
                guard self.isLifecycleCurrent(lifecycle) else {
                    throw ArmanError.tunnel("The tunnel start was cancelled")
                }
                var tunError: NSError?
                let configPath = MobileTunConfig(1500, &tunError)
                if let tunError { throw tunError }
                try self.openSocketPair()
                let generation = self.stateQueue.sync { () -> Int? in
                    guard self.lifecycleGeneration == lifecycle else { return nil }
                    self.running = true
                    self.pumpGeneration += 1
                    return self.pumpGeneration
                }
                guard let generation else {
                    throw ArmanError.tunnel("The tunnel start was cancelled")
                }
                try self.startHev(configPath: configPath, generation: generation)
                self.startPacketPump(generation: generation)
                self.startPathMonitor(generation: generation)
                guard self.isLifecycleCurrent(lifecycle) else {
                    throw ArmanError.tunnel("The tunnel start was cancelled")
                }
                self.store.dashboardAddress = MobileDashboardAddress()
                self.store.phase = "connected"
                self.store.lastError = ""
                self.logger.notice("Tunnel pipeline connected footprint=\(self.physicalFootprint())")
                completionHandler(nil)
            } catch {
                if self.isLifecycleCurrent(lifecycle) {
                    self.store.lastError = error.localizedDescription
                    self.fail(error)
                }
                completionHandler(error)
            }
        }
    }

    private func waitForReady(dataDir: String, lifecycle: Int) throws {
        let tokenURL = URL(fileURLWithPath: dataDir)
            .appendingPathComponent("local-api.token")
        for _ in 0..<300 {
            guard isLifecycleCurrent(lifecycle) else {
                throw ArmanError.tunnel("The tunnel start was cancelled")
            }
            if !MobileDashboardAddress().isEmpty,
               !MobileProxyAddress().isEmpty,
               FileManager.default.fileExists(atPath: tokenURL.path) {
                return
            }
            if !MobileRunning() {
                throw ArmanError.core(MobileLastError().isEmpty ? "The core stopped" : MobileLastError())
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ArmanError.core("The local API or proxy did not start in time")
    }

    private func openSocketPair() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw ArmanError.tunnel("socketpair failed: \(String(cString: strerror(errno)))")
        }
        for fd in fds {
            var nonblocking: Int32 = 1
            let fionbio = UInt(0x8004667e)
            if ioctl(fd, fionbio, &nonblocking) != 0 {
                close(fds[0])
                close(fds[1])
                throw ArmanError.tunnel("Could not make the packet socket non-blocking")
            }
        }
        var bufferSize: Int32 = 2 * 1024 * 1024
        _ = setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fds[0], SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        stateQueue.sync {
            self.socketPair = fds
        }
    }

    private func startHev(configPath: String, generation: Int) throws {
        let libraryFD = stateQueue.sync { self.socketPair[0] }
        let finished = DispatchSemaphore(value: 0)
        let token = UUID()
        hevReturned = false
        hevExited = false
        hevToken = token
        hevFinished = finished
        let thread = Thread { [weak self] in
            let result = configPath.withCString { path in
                arman_hev_run(path, libraryFD)
            }
            if let self {
                self.stateQueue.sync {
                    self.hevReturned = true
                    if self.socketPair[0] == libraryFD {
                        self.socketPair[0] = -1
                    }
                }
            }
            close(libraryFD)
            guard let self else {
                finished.signal()
                return
            }
            self.hevExitQueue.async {
                let message = result == 0
                    ? "hev-socks5-tunnel stopped unexpectedly"
                    : "hev-socks5-tunnel exited with code \(result)"
                self.fail(ArmanError.tunnel(message), generation: generation)
                self.stateQueue.sync {
                    self.hevExited = true
                }
                finished.signal()
                self.stateQueue.sync {
                    guard self.hevToken == token else { return }
                    self.hevThread = nil
                    self.hevFinished = nil
                    self.hevToken = nil
                }
            }
        }
        thread.name = "com.arman.vpn.hev"
        thread.qualityOfService = .userInitiated
        hevThread = thread
        thread.start()
    }

    private func startPacketPump(generation: Int) {
        let fileDescriptor = stateQueue.sync { self.socketPair[1] }
        let source = DispatchSource.makeReadSource(
            fileDescriptor: fileDescriptor,
            queue: ioQueue
        )
        source.setEventHandler { [weak self] in
            self?.drainTunnelPackets(generation: generation, fileDescriptor: fileDescriptor)
        }
        tunnelSource = source
        source.resume()
        readSystemPackets(generation, fileDescriptor: fileDescriptor)
    }

    private func readSystemPackets(_ generation: Int, fileDescriptor: Int32) {
        packetFlow.readPacketObjects { [weak self] packets in
            guard let self,
                  self.isRunning,
                  self.isCurrent(generation)
            else { return }
            for packet in packets {
                self.writeSystemPacket(
                    packet,
                    generation: generation,
                    fileDescriptor: fileDescriptor
                )
            }
            self.readSystemPackets(generation, fileDescriptor: fileDescriptor)
        }
    }

    private func writeSystemPacket(
        _ packet: NEPacket,
        generation: Int,
        fileDescriptor: Int32
    ) {
        let family: sa_family_t = packet.protocolFamily == sa_family_t(AF_INET6)
            ? sa_family_t(AF_INET6)
            : sa_family_t(AF_INET)
        var prefix = UInt32(family).bigEndian
        var datagram = Data()
        withUnsafeBytes(of: &prefix) { bytes in
            datagram.append(contentsOf: bytes)
        }
        datagram.append(packet.data)
        var writeError: Int32?
        stateQueue.sync {
            guard pumpGeneration == generation, socketPair[1] == fileDescriptor else { return }
            let written = datagram.withUnsafeBytes { bytes in
                write(fileDescriptor, bytes.baseAddress, bytes.count)
            }
            if written < 0 {
                writeError = errno
            }
        }
        // A full nonblocking socket is backpressure; TCP recovers from a dropped packet.
        if let writeError,
           writeError != EAGAIN,
           writeError != EWOULDBLOCK,
           writeError != ENOBUFS,
           writeError != EINTR,
           isCurrent(generation) {
            fail(ArmanError.tunnel("Writing to hev failed: \(String(cString: strerror(writeError)))"))
        }
    }

    private func drainTunnelPackets(generation: Int, fileDescriptor: Int32) {
        guard isCurrent(generation), stateQueue.sync(execute: { socketPair[1] == fileDescriptor }) else {
            return
        }
        let capacity = 65535
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }

        for _ in 0..<64 {
            guard isCurrent(generation) else { return }
            let count = read(fileDescriptor, buffer, capacity)
            if count <= 0 { return }
            guard count > MemoryLayout<UInt32>.size else { continue }
            let prefix = buffer.load(as: UInt32.self)
            let family = sa_family_t(UInt32(bigEndian: prefix))
            let data = Data(bytes: buffer.advanced(by: MemoryLayout<UInt32>.size), count: count - MemoryLayout<UInt32>.size)
            let packet = NEPacket(data: data, protocolFamily: family)
            packetFlow.writePacketObjects([packet])
        }
    }

    private func startPathMonitor(generation: Int) {
        let monitor = NWPathMonitor()
        var lastSignature: String?
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.isCurrent(generation) else { return }
            let interfaces = path.availableInterfaces
                .map { "\($0.name):\(String(describing: $0.type))" }
                .sorted()
                .joined(separator: ",")
            let signature = "\(path.status == .satisfied)|\(path.isConstrained)|\(path.isExpensive)|\(interfaces)"
            guard signature != lastSignature else { return }
            lastSignature = signature
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                let satisfied = path.status == .satisfied
                self.logger.notice("Network path changed satisfied=\(satisfied) signature=\(signature)")
                MobileNetworkChanged(satisfied)
                if !satisfied {
                    self.store.phase = "connecting"
                } else if self.isRunning {
                    self.store.phase = "connected"
                }
            }
            self.stateQueue.sync {
                self.pathUpdateWorkItem?.cancel()
                self.pathUpdateWorkItem = work
            }
            self.monitorQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
        startHealthTimer()
    }

    private func startHealthTimer() {
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            if !MobileRunning() {
                self.fail(ArmanError.core(MobileLastError().isEmpty ? "The core stopped" : MobileLastError()))
            } else {
                let dashboardReady = !MobileDashboardAddress().isEmpty
                let proxyReady = !MobileProxyAddress().isEmpty
                self.notReadyTicks = dashboardReady ? 0 : self.notReadyTicks + 1
                if self.notReadyTicks >= 22 {
                    self.fail(ArmanError.core("The local API stopped responding"))
                }
                let address = MobileDashboardAddress()
                if !address.isEmpty {
                    self.store.dashboardAddress = address
                }
                if !MobileIsOn() && !MobileConnectPending() {
                    self.fail(ArmanError.core("The VPN connection failed"))
                }
                self.healthTicks += 1
                if self.healthTicks % 15 == 0 {
                    self.logger.notice("Tunnel health footprint=\(self.physicalFootprint()) on=\(MobileIsOn()) pending=\(MobileConnectPending()) dashboard=\(dashboardReady) proxy=\(proxyReady)")
                }
            }
        }
        healthTimer = timer
        timer.resume()
    }

    private func shutdown(stopCore: Bool) {
        stateQueue.sync {
            self.running = false
            self.pumpGeneration += 1
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        let pathWork = stateQueue.sync { () -> DispatchWorkItem? in
            let work = self.pathUpdateWorkItem
            self.pathUpdateWorkItem = nil
            return work
        }
        pathWork?.cancel()
        healthTimer?.cancel()
        healthTimer = nil
        let source = tunnelSource
        tunnelSource = nil
        let packetFD = stateQueue.sync { () -> Int32 in
            let fileDescriptor = self.socketPair[1]
            self.socketPair[1] = -1
            return fileDescriptor
        }
        if packetFD >= 0 {
            Darwin.shutdown(packetFD, SHUT_RDWR)
            if source != nil {
                ioQueue.sync {
                    close(packetFD)
                }
            } else {
                close(packetFD)
            }
        }
        source?.cancel()

        let hevState = stateQueue.sync { () -> (Bool, Bool, Bool) in
            (self.hevThread != nil, !self.hevExited, self.hevReturned)
        }
        var hevStopped = true
        if hevState.0 && hevState.1 {
            if !hevState.2 {
                arman_hev_quit()
            }
            if let finished = hevFinished,
               finished.wait(timeout: .now() + 2) != .success {
                hevStopped = false
                stateQueue.sync {
                    if self.socketPair[0] >= 0 {
                        self.socketPair[0] = -1
                    }
                }
            }
        }
        if hevStopped {
            hevFinished = nil
            hevThread = nil
            hevToken = nil
        }
        closeSocketPair()
        MobileStopTun()
        if stopCore {
            let stopped = MobileStop()
            coreStarted = false
            if stopped, !coreToken.isEmpty {
                store.tunnelCoreReleasedToken = coreToken
                store.tunnelCorePID = 0
                store.tunnelCoreOwner = ""
            }
        }
    }

    private func closeSocketPair() {
        let descriptors = stateQueue.sync { () -> [Int32] in
            let current = self.socketPair
            self.socketPair = [-1, -1]
            return current
        }
        for descriptor in descriptors where descriptor >= 0 {
            close(descriptor)
        }
    }

    private func fail(_ error: Error, generation: Int? = nil) {
        logger.error("Tunnel failed: \(error.localizedDescription)")
        let accepted = stateQueue.sync { () -> Bool in
            if let generation, self.pumpGeneration != generation { return false }
            guard !self.failing else { return false }
            self.failing = true
            self.lifecycleGeneration += 1
            self.running = false
            self.pumpGeneration += 1
            self.store.lastError = error.localizedDescription
            self.store.phase = "disconnected"
            self.store.dashboardAddress = ""
            return true
        }
        guard accepted else { return }
        worker.async { [weak self] in
            guard let self else { return }
            self.shutdown(stopCore: true)
            self.cancelTunnelWithError(error)
        }
    }

    private func finish(
        _ completionHandler: @escaping (Error?) -> Void,
        _ error: Error
    ) {
        store.lastError = error.localizedDescription
        store.phase = "disconnected"
        if !coreToken.isEmpty {
            store.tunnelCoreReleasedToken = coreToken
            store.tunnelCorePID = 0
            store.tunnelCoreOwner = ""
        }
        completionHandler(error)
    }

    private func physicalFootprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    private var isRunning: Bool {
        stateQueue.sync { running }
    }

    private func isLifecycleCurrent(_ lifecycle: Int) -> Bool {
        stateQueue.sync { lifecycleGeneration == lifecycle }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        stateQueue.sync { pumpGeneration == generation }
    }

    private let worker = DispatchQueue(label: "com.arman.vpn.tunnel.worker", qos: .utility)
}
