#if PAID_TUNNEL_APP
import Darwin
import Flutter
import Foundation
import Mobile
import NetworkExtension
import os
import UIKit

final class IosCorePlugin: NSObject, FlutterPlugin {
    private let channel: FlutterMethodChannel
    private let store = SharedVPNStore.shared
    private let logger = Logger(subsystem: "com.arman.vpn", category: "core")
    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectAttempts = 0
    private var managerLoading = false
    private var managerLoadCompletions: [(NETunnelProviderManager?) -> Void] = []
    private var managerLoadID: UInt64 = 0
    private var managerLoadTimeout: DispatchWorkItem?
    private var managerLoadFailedAt: Date?
    private var restoreSaveTimeout: DispatchWorkItem?
    private var restoringVPN = false
    private var vpnStartPending = false
    private var vpnOperationID: UInt64 = 0
    private var providerStatusGeneration: UInt64 = 0
    private var providerStatusRequestID: UInt64 = 0

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "app/ios",
            binaryMessenger: registrar.messenger()
        )
        let instance = IosCorePlugin(channel: channel)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleVPNStatusChange()
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.restoreDesiredVPN()
        }
        DispatchQueue.main.async { [weak self] in
            self?.restoreDesiredVPN()
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "dataDir":
            complete(result) {
                try ArmanConfig.dataDirectory().path
            }
        case "startCore":
            startCore(result)
        case "isRunning":
            result(MobileRunning())
        case "dashboardAddress":
            if store.desiredOn || coreOwnerIsAlive() {
                result(store.dashboardAddress)
            } else {
                result(MobileDashboardAddress())
            }
        case "vpnActive":
            if store.desiredOn || coreOwnerIsAlive() {
                result(true)
            } else if let manager {
                result(isActive(manager.connection.status))
            } else {
                result(false)
            }
        case "setOn":
            guard let args = call.arguments as? [String: Any] else {
                result(FlutterError(code: "invalid_arguments", message: nil, details: nil))
                return
            }
            setVPN(on: args["on"] as? Bool ?? false, result: result)
        case "openUrl":
            guard let args = call.arguments as? [String: Any],
                  let value = args["url"] as? String,
                  let url = URL(string: value),
                  ["http", "https", "tg"].contains(url.scheme?.lowercased() ?? "")
            else {
                result(false)
                return
            }
            UIApplication.shared.open(url, options: [:]) { opened in
                result(opened)
            }
        case "abi":
            result("arm64")
        case "isTv":
            result(false)
        case "setWebViewProxy":
            result(false)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startCore(_ result: @escaping FlutterResult) {
        main.async { [weak self] in
            guard let self else {
                result(nil)
                return
            }
            let managerLoaded = self.manager != nil
            let tunnelActive = self.manager.map { self.isActive($0.connection.status) } ?? false
            self.worker.async { [weak self] in
                guard let self else {
                    result(nil)
                    return
                }
                if self.store.desiredOn || tunnelActive || self.coreOwnerIsAlive() {
                    if MobileRunning(), !MobileStop() {
                        self.main.async { result("The app core did not stop in time") }
                        return
                    }
                    self.main.async { result(nil) }
                    return
                }
                if MobileRunning() {
                    self.main.async { result(nil) }
                    return
                }
                do {
                    let directory = try ArmanConfig.dataDirectory()
                    self.logger.notice("Starting local core manager_loaded=\(managerLoaded)")
                    self.store.dashboardAddress = ""
                    try MobileCore.start(dataDir: directory.path, on: false)
                    self.store.phase = "disconnected"
                    self.store.lastError = ""
                    self.logger.notice("Local core started")
                    self.main.async { result(nil) }
                } catch {
                    self.store.lastError = (error as NSError).localizedDescription
                    self.main.async {
                        result((error as NSError).localizedDescription)
                    }
                }
            }
        }
    }

    private func currentCoreOwnerToken() -> String {
        let owner = store.tunnelCoreOwner
        guard !owner.isEmpty else { return store.tunnelCoreToken }
        guard let token = owner.split(separator: ":").first else { return "" }
        return String(token)
    }

    private func coreOwnerIsAlive() -> Bool {
        let owner = store.tunnelCoreOwner
        if !owner.isEmpty {
            let parts = owner.split(separator: ":")
            guard parts.count == 2, let pid = Int32(String(parts[1])) else { return false }
            if store.tunnelCoreReleasedToken == String(parts[0]) { return false }
            return processIsAlive(pid)
        }
        let token = store.tunnelCoreToken
        guard !token.isEmpty, store.tunnelCoreReleasedToken != token else { return false }
        return processIsAlive(store.tunnelCorePID)
    }

    private func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func makeTunnelProtocol() throws -> NETunnelProviderProtocol {
        let tunnelProtocol = NETunnelProviderProtocol()
        tunnelProtocol.providerBundleIdentifier = ArmanConfig.tunnelBundleIdentifier
        tunnelProtocol.serverAddress = "Arman VPN"
        tunnelProtocol.disconnectOnSleep = false
        tunnelProtocol.includeAllNetworks = true
        tunnelProtocol.enforceRoutes = true
        let coreToken = UUID().uuidString
        store.tunnelCoreReleasedToken = ""
        tunnelProtocol.providerConfiguration = [
            "dataDir": try ArmanConfig.dataDirectory().path,
            "coreToken": coreToken,
        ]
        return tunnelProtocol
    }

    private func setVPN(on: Bool, result: @escaping FlutterResult) {
        store.desiredOn = on
        vpnOperationID += 1
        providerStatusGeneration += 1
        providerStatusRequestID += 1
        let operationID = vpnOperationID
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        restoreSaveTimeout?.cancel()
        restoreSaveTimeout = nil
        reconnectAttempts = 0
        restoringVPN = false
        vpnStartPending = on
        worker.async { [weak self] in
            guard let self else { return }
            if MobileRunning(), !MobileStop() {
                self.main.async {
                    guard self.vpnOperationID == operationID else {
                        result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                        return
                    }
                    self.vpnStartPending = false
                    self.store.desiredOn = false
                    self.store.lastError = "The app core did not stop in time"
                    self.store.phase = "disconnected"
                    result(FlutterError(code: "core_handoff_failed", message: self.store.lastError, details: nil))
                }
                return
            }
            self.store.dashboardAddress = ""
            self.loadManager { [weak self] manager in
                guard let self else { return }
                guard self.vpnOperationID == operationID else {
                    result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                    return
                }
                guard let manager else {
                    self.vpnStartPending = false
                    self.failTunnelOperation(
                        result,
                        operationID: operationID,
                        code: "vpn_unavailable",
                        message: "The VPN configuration could not be loaded"
                    )
                    return
                }
                self.manager = manager
                manager.localizedDescription = "Arman VPN"
                if !on {
                    self.store.phase = "disconnected"
                    self.store.lastError = ""
                    manager.connection.stopVPNTunnel()
                    self.restartLocalCore(result, operationID: operationID)
                    return
                }

                self.store.phase = "connecting"
                self.store.lastError = ""

                let tunnelProtocol: NETunnelProviderProtocol
                do {
                    tunnelProtocol = try self.makeTunnelProtocol()
                } catch {
                    self.failTunnelOperation(
                        result,
                        operationID: operationID,
                        code: "vpn_configuration",
                        message: error.localizedDescription
                    )
                    return
                }
                manager.protocolConfiguration = tunnelProtocol
                manager.isEnabled = true
                manager.isOnDemandEnabled = false
                logger.notice("Saving VPN configuration on=\(on)")
                manager.saveToPreferences { error in
                    self.main.async {
                        guard self.vpnOperationID == operationID else {
                            result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                            return
                        }
                        guard self.store.desiredOn else {
                            self.vpnStartPending = false
                            result(FlutterError(code: "vpn_cancelled", message: "The VPN was turned off", details: nil))
                            return
                        }
                        self.vpnStartPending = false
                        if let error {
                            self.failTunnelOperation(
                                result,
                                operationID: operationID,
                                code: "vpn_configuration",
                                message: error.localizedDescription
                            )
                            return
                        }
                        do {
                            self.logger.notice("Starting VPN tunnel")
                            try manager.connection.startVPNTunnel(options: nil)
                            self.waitForTunnel(result, operationID: operationID)
                        } catch {
                            self.failTunnelOperation(
                                result,
                                operationID: operationID,
                                code: "vpn_denied",
                                message: error.localizedDescription
                            )
                        }
                    }
                }
            }
        }
    }

    private func restartLocalCore(
        _ result: @escaping FlutterResult,
        operationID: UInt64,
        verifyManager: Bool = true,
        preserveError: Bool = false
    ) {
        worker.async { [weak self] in
            guard let self else { return }
            func isCurrent() -> Bool {
                self.vpnOperationID == operationID && !self.store.desiredOn
            }
            guard isCurrent() else {
                self.main.async {
                    result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                }
                return
            }
            if verifyManager, self.manager == nil {
                self.loadManager { [weak self] _ in
                    self?.main.async {
                        guard let self else { return }
                        guard self.vpnOperationID == operationID, !self.store.desiredOn else {
                            result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                            return
                        }
                        guard self.manager != nil else {
                            result(FlutterError(
                                code: "core_restart_failed",
                                message: "The VPN state could not be verified",
                                details: nil
                            ))
                            return
                        }
                        self.restartLocalCore(
                            result,
                            operationID: operationID,
                            verifyManager: false,
                            preserveError: preserveError
                        )
                    }
                }
                return
            }
            if let manager = self.manager, self.isActive(manager.connection.status) {
                manager.connection.stopVPNTunnel()
            }
            for _ in 0..<100 {
                guard isCurrent() else {
                    self.main.async {
                        result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                    }
                    return
                }
                if let manager = self.manager,
                   manager.connection.status != .disconnected && manager.connection.status != .invalid {
                    Thread.sleep(forTimeInterval: 0.1)
                } else {
                    break
                }
            }
            if let manager = self.manager,
               manager.connection.status != .disconnected && manager.connection.status != .invalid {
                self.main.async {
                    result(FlutterError(code: "core_restart_failed", message: "The VPN did not stop in time", details: nil))
                }
                return
            }
            var emptyOwnerChecks = 0
            var ownerReleased = false
            for _ in 0..<200 {
                guard isCurrent() else {
                    self.main.async {
                        result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                    }
                    return
                }
                let ownerToken = self.currentCoreOwnerToken()
                if ownerToken.isEmpty {
                    emptyOwnerChecks += 1
                    if emptyOwnerChecks >= 2 {
                        ownerReleased = true
                        break
                    }
                } else {
                    emptyOwnerChecks = 0
                    if self.store.tunnelCoreReleasedToken == ownerToken || !self.coreOwnerIsAlive() {
                        ownerReleased = true
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard ownerReleased else {
                self.main.async {
                    result(FlutterError(code: "core_restart_failed", message: "The VPN extension did not release the core", details: nil))
                }
                return
            }
            var lastError = "The VPN core did not stop in time"
            for _ in 0..<50 {
                guard isCurrent() else {
                    self.main.async {
                        result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                    }
                    return
                }
                do {
                    let directory = try ArmanConfig.dataDirectory()
                    if !MobileRunning() {
                        try MobileCore.start(dataDir: directory.path, on: false)
                    }
                    for _ in 0..<50 where MobileDashboardAddress().isEmpty {
                        guard isCurrent() else {
                            self.main.async {
                                result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                            }
                            return
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    guard !MobileDashboardAddress().isEmpty else {
                        lastError = MobileLastError().isEmpty ? "The local API did not start" : MobileLastError()
                        continue
                    }
                    self.store.dashboardAddress = ""
                    self.store.phase = "disconnected"
                    if !preserveError {
                        self.store.lastError = ""
                    }
                    self.main.async { result(nil) }
                    return
                } catch {
                    lastError = error.localizedDescription
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            self.main.async {
                result(FlutterError(code: "core_restart_failed", message: lastError, details: nil))
            }
        }
    }

    private func failTunnelOperation(
        _ result: @escaping FlutterResult,
        operationID: UInt64,
        code: String,
        message: String
    ) {
        main.async {
            guard self.vpnOperationID == operationID else {
                result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was superseded", details: nil))
                return
            }
            self.providerStatusGeneration += 1
            self.providerStatusRequestID += 1
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.restoreSaveTimeout?.cancel()
            self.restoreSaveTimeout = nil
            self.restoringVPN = false
            self.vpnStartPending = false
            self.store.desiredOn = false
            self.store.dashboardAddress = ""
            self.store.lastError = message
            self.store.phase = "disconnected"
            if let manager = self.manager, self.isActive(manager.connection.status) {
                manager.connection.stopVPNTunnel()
            }
            self.restartLocalCore({ recovery in
                if let error = recovery as? FlutterError {
                    if error.code == "vpn_cancelled" {
                        result(error)
                        return
                    }
                    result(FlutterError(
                        code: "core_restart_failed",
                        message: "\(message) \(error.message ?? "The local core could not be restored")",
                        details: nil
                    ))
                    return
                }
                result(FlutterError(code: code, message: message, details: nil))
            }, operationID: operationID, preserveError: true)
        }
    }

    private func waitForTunnel(_ result: @escaping FlutterResult, operationID: UInt64) {
        tunnelWaitQueue.async { [weak self] in
            guard let self else { return }
            var disconnectedGrace = 30
            for _ in 0..<600 {
                guard self.vpnOperationID == operationID, self.store.desiredOn else {
                    self.main.async {
                        result(FlutterError(code: "vpn_cancelled", message: "The VPN operation was cancelled", details: nil))
                    }
                    return
                }
                if !self.store.dashboardAddress.isEmpty,
                   let manager = self.manager,
                   manager.connection.status == .connected {
                    self.main.async { result(nil) }
                    return
                }
                if !self.store.lastError.isEmpty {
                    self.failTunnelOperation(
                        result,
                        operationID: operationID,
                        code: "vpn_failed",
                        message: self.store.lastError
                    )
                    return
                }
                if let manager = self.manager,
                   manager.connection.status == .disconnected || manager.connection.status == .invalid {
                    if disconnectedGrace > 0 {
                        disconnectedGrace -= 1
                    } else {
                        self.failTunnelOperation(
                            result,
                            operationID: operationID,
                            code: "vpn_denied",
                            message: "The VPN configuration was rejected"
                        )
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            self.failTunnelOperation(
                result,
                operationID: operationID,
                code: "vpn_timeout",
                message: "The VPN core did not become ready in time"
            )
        }
    }

    private func loadManager(completion: @escaping (NETunnelProviderManager?) -> Void) {
        main.async {
            if let manager = self.manager {
                completion(manager)
                return
            }
            if let failedAt = self.managerLoadFailedAt,
               Date().timeIntervalSince(failedAt) < 10 {
                completion(nil)
                return
            }
            if self.managerLoading {
                self.managerLoadCompletions.append(completion)
                return
            }
            self.managerLoading = true
            self.managerLoadID += 1
            let loadID = self.managerLoadID
            self.managerLoadCompletions = [completion]
            self.logger.notice("Loading VPN configurations")
            let timeout = DispatchWorkItem { [weak self] in
                self?.finishManagerLoad(nil, loadID: loadID)
            }
            self.managerLoadTimeout = timeout
            self.main.asyncAfter(deadline: .now() + 3, execute: timeout)
            NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
                self?.main.async {
                    guard let self, self.managerLoadID == loadID else { return }
                    guard error == nil, let managers else {
                        self.finishManagerLoad(nil, loadID: loadID)
                        return
                    }
                    let tunnelID = ArmanConfig.tunnelBundleIdentifier
                    let matching = managers.filter {
                        ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                            .providerBundleIdentifier == tunnelID
                    }
                    let selected = matching.first(where: { self.isActive($0.connection.status) })
                        ?? matching.first(where: { $0.isEnabled })
                        ?? matching.first
                        ?? NETunnelProviderManager()
                    let duplicates = matching.filter { $0 !== selected }
                    self.manager = selected
                    self.finishManagerLoad(selected, loadID: loadID)
                    self.removeManagers(duplicates) {}
                }
            }
        }
    }

    private func finishManagerLoad(
        _ manager: NETunnelProviderManager?,
        loadID: UInt64
    ) {
        guard managerLoadID == loadID else { return }
        managerLoadID += 1
        managerLoadTimeout?.cancel()
        managerLoadTimeout = nil
        managerLoading = false
        managerLoadFailedAt = manager == nil ? Date() : nil
        let completions = managerLoadCompletions
        managerLoadCompletions.removeAll()
        logger.notice("VPN configuration load completed success=\(manager != nil)")
        for completion in completions {
            completion(manager)
        }
    }

    private func removeManagers(
        _ managers: [NETunnelProviderManager],
        completion: @escaping () -> Void
    ) {
        guard let first = managers.first else {
            completion()
            return
        }
        first.removeFromPreferences { _ in
            self.main.async {
                self.removeManagers(Array(managers.dropFirst()), completion: completion)
            }
        }
    }

    private func requestProviderStatus(_ connection: NEVPNConnection) {
        guard let session = connection as? NETunnelProviderSession else { return }
        let generation = providerStatusGeneration
        providerStatusRequestID += 1
        let requestID = providerStatusRequestID
        do {
            try session.sendProviderMessage(Data("status".utf8)) { [weak self] response in
                guard let self,
                      let response,
                      let address = String(data: response, encoding: .utf8),
                      !address.isEmpty
                else { return }
                self.main.async {
                    guard self.providerStatusGeneration == generation,
                          self.providerStatusRequestID == requestID,
                          self.manager?.connection === connection,
                          connection.status == .connected,
                          self.store.desiredOn
                    else { return }
                    self.store.dashboardAddress = address
                    self.reconnectAttempts = 0
                }
            }
        } catch {
            return
        }
    }

    private func handleVPNStatusChange() {
        guard let connection = manager?.connection else { return }
        logger.notice("VPN status changed raw=\(connection.status.rawValue)")
        let active = isActive(connection.status)
        if active {
            if connection.status == .connected || connection.status == .reasserting {
                requestProviderStatus(connection)
            }
            restoringVPN = false
            vpnStartPending = false
            store.phase = connection.status == .connected ? "connected" : "connecting"
            return
        }
        providerStatusGeneration += 1
        providerStatusRequestID += 1
        if connection.status == .disconnected || connection.status == .invalid {
            store.dashboardAddress = ""
        }
        if !store.desiredOn {
            store.phase = "disconnected"
            return
        }
        store.phase = "disconnected"
        if connection.status == .disconnected {
            scheduleReconnect()
        }
    }

    private func restoreDesiredVPN() {
        guard store.desiredOn, !vpnStartPending, !restoringVPN else { return }
        let requestedOperation = vpnOperationID
        worker.async { [weak self] in
            guard let self,
                  self.vpnOperationID == requestedOperation,
                  self.store.desiredOn,
                  !self.vpnStartPending,
                  !self.restoringVPN else { return }
            if MobileRunning() {
                guard MobileStop() else {
                    self.store.desiredOn = false
                    self.store.lastError = "The app core did not stop in time"
                    self.store.phase = "disconnected"
                    return
                }
            }
            guard self.vpnOperationID == requestedOperation, self.store.desiredOn else { return }
            self.store.dashboardAddress = ""
            self.loadManager { [weak self] manager in
                guard let self,
                      self.vpnOperationID == requestedOperation,
                      !self.vpnStartPending,
                      !self.restoringVPN else { return }
                guard let manager else {
                    self.failTunnelOperation(
                        { _ in },
                        operationID: requestedOperation,
                        code: "vpn_unavailable",
                        message: "The VPN configuration could not be loaded"
                    )
                    return
                }
                self.manager = manager
                guard !self.restoringVPN, !self.isActive(manager.connection.status) else { return }
                self.restoringVPN = true
                self.vpnStartPending = true
                self.vpnOperationID += 1
                self.providerStatusGeneration += 1
                self.providerStatusRequestID += 1
                let operationID = self.vpnOperationID
                self.reconnectAttempts = 0
                do {
                    manager.localizedDescription = "Arman VPN"
                    manager.protocolConfiguration = try self.makeTunnelProtocol()
                    manager.isEnabled = true
                    manager.isOnDemandEnabled = false
                    let saveTimeout = DispatchWorkItem { [weak self] in
                        guard let self, self.vpnOperationID == operationID else { return }
                        self.restoreSaveTimeout = nil
                        self.vpnOperationID += 1
                        let timeoutOperation = self.vpnOperationID
                        self.failTunnelOperation(
                            { _ in },
                            operationID: timeoutOperation,
                            code: "vpn_timeout",
                            message: "The VPN configuration save timed out"
                        )
                    }
                    self.restoreSaveTimeout = saveTimeout
                    self.main.asyncAfter(deadline: .now() + 10, execute: saveTimeout)
                    manager.saveToPreferences { error in
                        self.main.async {
                            self.restoreSaveTimeout?.cancel()
                            self.restoreSaveTimeout = nil
                            guard self.vpnOperationID == operationID else { return }
                            self.restoringVPN = false
                            self.vpnStartPending = false
                            guard self.store.desiredOn else { return }
                            if let error {
                                self.failTunnelOperation(
                                    { _ in },
                                    operationID: operationID,
                                    code: "vpn_configuration",
                                    message: error.localizedDescription
                                )
                                return
                            }
                            do {
                                try manager.connection.startVPNTunnel(options: nil)
                                self.waitForTunnel({ _ in }, operationID: operationID)
                            } catch {
                                self.failTunnelOperation(
                                    { _ in },
                                    operationID: operationID,
                                    code: "vpn_denied",
                                    message: error.localizedDescription
                                )
                            }
                        }
                    }
                } catch {
                    self.restoreSaveTimeout?.cancel()
                    self.restoreSaveTimeout = nil
                    guard self.vpnOperationID == operationID else { return }
                    self.failTunnelOperation(
                        { _ in },
                        operationID: operationID,
                        code: "vpn_configuration",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard !vpnStartPending else { return }
        guard reconnectAttempts < 3 else {
            failTunnelOperation(
                { _ in },
                operationID: vpnOperationID,
                code: "vpn_failed",
                message: store.lastError.isEmpty ? "The VPN reconnect attempts were exhausted" : store.lastError
            )
            return
        }
        reconnectWorkItem?.cancel()
        reconnectAttempts += 1
        let operationID = vpnOperationID
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.vpnOperationID == operationID,
                  !self.vpnStartPending,
                  self.store.desiredOn,
                  let manager = self.manager,
                  manager.connection.status == .disconnected || manager.connection.status == .invalid
            else { return }
            do {
                try manager.connection.startVPNTunnel(options: nil)
            } catch {
                self.store.lastError = error.localizedDescription
                self.store.phase = "disconnected"
                if self.reconnectAttempts >= 3 {
                    self.failTunnelOperation(
                        { _ in },
                        operationID: operationID,
                        code: "vpn_failed",
                        message: self.store.lastError
                    )
                } else {
                    self.scheduleReconnect()
                }
            }
        }
        reconnectWorkItem = work
        main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func isActive(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connecting, .connected, .reasserting:
            return true
        default:
            return false
        }
    }

    private func complete(
        _ result: @escaping FlutterResult,
        _ body: () throws -> Any?
    ) {
        do {
            result(try body())
        } catch {
            result(FlutterError(code: "ios_error", message: error.localizedDescription, details: nil))
        }
    }

    private let worker = DispatchQueue(label: "com.arman.vpn.core", qos: .utility)
    private let tunnelWaitQueue = DispatchQueue(label: "com.arman.vpn.tunnel-wait", qos: .utility)
    private let main = DispatchQueue.main
}
#endif
