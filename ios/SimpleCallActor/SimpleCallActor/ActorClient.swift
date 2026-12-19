import Foundation
import Network
import AVFoundation
import UIKit

@MainActor
final class ActorClient: ObservableObject {
    @Published var isBound: Bool = false
    @Published var connectionState: ActorConnectionState = .searching
    @Published var statusDetail: String = "Looking for your Actual phone on Wi-Fi or Hotspot..."
    @Published var errorBanner: String? = nil

    @Published var callState: RemoteCallState = .idle
    @Published var activeNumber: String = ""
    @Published var callDurationSec: Int = 0
    @Published var muted: Bool = false
    @Published var speakerOn: Bool = false
    @Published var aecEnabled: Bool = true

    @Published var simSlots: [SimSlotInfo] = SimSlotInfo.defaults
    @Published var selectedSimSlot: Int = 0
    @Published var recents: [RecentCallEntry] = []
    @Published var lastSms: String? = nil

    @Published var discoveredHostIp: String? = nil
    @Published var manualHostIp: String = ""

    var isInCall: Bool {
        callState == .dialing || callState == .ringing || callState == .active
    }

    private struct PendingHangup {
        let requestId: String?
        let number: String
        let simSlot: Int
        let reason: String
        let createdAt: Date
        var sendFailed: Bool = false
    }

    private let deviceId: String
    private var webSocketTask: URLSessionWebSocketTask?
    private let urlSession = URLSession(configuration: .default)
    private var browser: NWBrowser?
    private var probeTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var durationTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var hangupRetryTask: Task<Void, Never>?
    private var endResetTask: Task<Void, Never>?
    private var audioBridge: IosUdpAudioBridge?
    private var activeSessionToken: String?
    private var activeRequestId: String?
    private var currentCallRecorded: Bool = false
    private var pendingHangup: PendingHangup?
    private var reconnectAttempt: Int = 0
    private var pendingPasscode: String?

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let deviceId = "actor_device_id"
        static let boundHostIp = "actor_bound_ip"
        static let boundToken = "actor_bound_token"
        static let isBound = "actor_is_bound"
        static let recents = "actor_recents_json"
        static let simSlot = "actor_selected_sim"
        static let aecEnabled = "actor_aec_enabled"
    }

    init() {
        if let existing = defaults.string(forKey: Keys.deviceId), !existing.isEmpty {
            self.deviceId = existing
        } else {
            let created = "ios-\(UUID().uuidString.prefix(8))"
            defaults.set(created, forKey: Keys.deviceId)
            self.deviceId = created
        }

        self.isBound = defaults.bool(forKey: Keys.isBound)
        self.discoveredHostIp = defaults.string(forKey: Keys.boundHostIp)
        self.manualHostIp = self.discoveredHostIp ?? ""
        self.selectedSimSlot = defaults.integer(forKey: Keys.simSlot)
        if defaults.object(forKey: Keys.aecEnabled) != nil {
            self.aecEnabled = defaults.bool(forKey: Keys.aecEnabled)
        }
        if let raw = defaults.data(forKey: Keys.recents),
           let decoded = try? JSONDecoder().decode([RecentCallEntry].self, from: raw) {
            self.recents = decoded
        }

        startDiscovery()
    }

    func handleAppBecameActive() {
        guard isBound else { return }
        if let task = webSocketTask, connectionState == .connected {
            let hostIp = discoveredHostIp ?? defaults.string(forKey: Keys.boundHostIp) ?? ""
            task.sendPing { [weak self] error in
                guard let self, error != nil else { return }
                Task { @MainActor in
                    self.handleSocketClosed(task: task, hostIp: hostIp)
                }
            }
            if let pendingHangup, Date().timeIntervalSince(pendingHangup.createdAt) < 30 {
                sendHangupEnvelope(pendingHangup)
            }
        } else if connectionState != .connecting,
                  let ip = discoveredHostIp ?? defaults.string(forKey: Keys.boundHostIp),
                  !ip.isEmpty,
                  let token = defaults.string(forKey: Keys.boundToken),
                  !token.isEmpty {
            connectWebSocket(ip: ip, pin: nil, token: token)
        }
    }

    func selectSimSlot(_ slot: Int) {
        selectedSimSlot = slot
        defaults.set(slot, forKey: Keys.simSlot)
    }

    func toggleMute() {
        muted.toggle()
        audioBridge?.setMuted(muted)
    }

    func toggleSpeaker() {
        speakerOn.toggle()
        audioBridge?.setSpeaker(speakerOn)
    }

    func toggleAec(_ enabled: Bool) {
        aecEnabled = enabled
        defaults.set(enabled, forKey: Keys.aecEnabled)
    }

    func startDiscovery() {
        errorBanner = nil
        connectionState = .searching
        statusDetail = "Looking for your Actual phone on Wi-Fi or Hotspot..."
        discoveredHostIp = defaults.string(forKey: Keys.boundHostIp)

        stopBrowser()
        let descriptor = NWBrowser.Descriptor.bonjour(type: ActorConstants.mdnsServiceType, domain: "local.")
        let params = NWParameters.tcp
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        self.browser = nwBrowser

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for result in results {
                if case let .service(name, type, domain, _) = result.endpoint {
                    Task { @MainActor in
                        self.resolveBonjourEndpoint(name: name, type: type, domain: domain)
                    }
                }
            }
        }
        nwBrowser.start(queue: .main)

        probeTask = Task { [weak self] in
            await self?.probeCommonHostAddresses()
        }
    }

    private func stopBrowser() {
        browser?.cancel()
        browser = nil
        probeTask?.cancel()
        probeTask = nil
    }

    private func resolveBonjourEndpoint(name: String, type: String, domain: String) {
        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state,
               case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint {
                let ip = Self.cleanHostString(String(describing: host))
                connection.cancel()
                Task { @MainActor in
                    self.handleHostFound(ip)
                }
            } else if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: .main)
    }

    private func probeCommonHostAddresses() async {
        var candidates: [String] = []
        if let saved = defaults.string(forKey: Keys.boundHostIp), !saved.isEmpty {
            candidates.append(saved)
        }
        if !manualHostIp.trimmingCharacters(in: .whitespaces).isEmpty {
            candidates.append(manualHostIp.trimmingCharacters(in: .whitespaces))
        }
        // Standard Android Hotspot / iPhone Hotspot / common gateway router IPs
        candidates.append(contentsOf: ["192.168.43.1", "192.168.49.1", "172.20.10.2", "172.20.10.3"])

        // Probe local /24 subnet derived from iPhone's active en0 IP
        if let localIp = Self.getLocalWiFiAddress() {
            let parts = localIp.split(separator: ".")
            if parts.count == 4 {
                let prefix = "\(parts[0]).\(parts[1]).\(parts[2])."
                for hostNum in 1...254 {
                    let ip = "\(prefix)\(hostNum)"
                    if ip != localIp {
                        candidates.append(ip)
                    }
                }
            }
        }

        let unique = Array(NSOrderedSet(array: candidates).compactMap { $0 as? String })
        await withTaskGroup(of: String?.self) { group in
            var index = 0
            let batchSize = 24
            while index < unique.count && !Task.isCancelled {
                if connectionState == .connected || connectionState == .connecting {
                    return
                }
                let slice = unique[index..<min(index + batchSize, unique.count)]
                index += batchSize
                for ip in slice {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let reachable = await Self.tcpProbe(ip: ip, port: ActorConstants.wsPort, timeoutMs: 320)
                        return reachable ? ip : nil
                    }
                }
                for await found in group {
                    if let found {
                        await MainActor.run {
                            self.handleHostFound(found)
                        }
                        group.cancelAll()
                        return
                    }
                }
            }
        }

        if !Task.isCancelled && discoveredHostIp == nil && !isBound {
            connectionState = .disconnected
            statusDetail = "Actual phone not found yet. Make sure both phones are on the same Wi-Fi or Hotspot."
        }
    }

    private func handleHostFound(_ ip: String) {
        if discoveredHostIp == ip && (connectionState == .connected || connectionState == .connecting) { return }
        discoveredHostIp = ip
        manualHostIp = ip

        if isBound, let token = defaults.string(forKey: Keys.boundToken), !token.isEmpty {
            connectWebSocket(ip: ip, pin: nil, token: token)
        } else {
            connectionState = .foundNeedsPasscode
            statusDetail = "Found your Actual phone at \(ip)"
        }
    }

    func connectWithManualIp(_ ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorBanner = nil
        discoveredHostIp = trimmed
        manualHostIp = trimmed
        if isBound, let token = defaults.string(forKey: Keys.boundToken), !token.isEmpty {
            connectWebSocket(ip: trimmed, pin: nil, token: token)
        } else {
            connectionState = .foundNeedsPasscode
            statusDetail = "Ready to pair with \(trimmed)"
        }
    }

    func submitPasscode(_ rawPin: String) {
        let pin = rawPin.filter(\.isNumber)
        guard pin.count == 6 else {
            errorBanner = "Enter the 6-digit passcode shown on your Actual phone."
            return
        }
        guard let ip = discoveredHostIp ?? (manualHostIp.isEmpty ? nil : manualHostIp) else {
            errorBanner = "Actual phone not found yet. Check Wi-Fi or Hotspot, or enter its IP."
            return
        }
        errorBanner = nil
        connectWebSocket(ip: ip, pin: pin, token: nil)
    }

    private func connectWebSocket(ip: String, pin: String?, token: String?) {
        closeSocketOnly()
        pendingPasscode = pin
        connectionState = .connecting
        statusDetail = "Connecting to Actual phone..."

        guard let url = URL(string: "ws://\(ip):\(ActorConstants.wsPort)") else {
            errorBanner = "Invalid Actual phone address."
            connectionState = .disconnected
            return
        }

        let task = urlSession.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        sendEnvelope(
            SignalingEnvelope(
                type: "HELLO",
                deviceId: deviceId,
                deviceName: UIDevice.current.name,
                role: "terminal",
                timestamp: Int64(Date().timeIntervalSince1970 * 1000)
            )
        )
        sendEnvelope(
            SignalingEnvelope(
                type: "AUTH",
                deviceId: deviceId,
                token: token,
                pin: pin
            )
        )

        receiveLoop(task: task, hostIp: ip)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, hostIp: String) {
        task.receive { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                guard task === self.webSocketTask else { return }
                switch result {
                case .success(let message):
                    if case let .string(text) = message {
                        self.handleIncomingText(text, hostIp: hostIp)
                    }
                    self.receiveLoop(task: task, hostIp: hostIp)
                case .failure:
                    self.handleSocketClosed(task: task, hostIp: hostIp)
                }
            }
        }
    }

    private func handleIncomingText(_ text: String, hostIp: String) {
        guard let data = text.data(using: .utf8),
              let env = try? JSONDecoder().decode(SignalingEnvelope.self, from: data) else {
            return
        }

        switch env.type {
        case "AUTH_OK":
            let token = env.sessionToken ?? ""
            activeSessionToken = token
            pendingPasscode = nil
            discoveredHostIp = hostIp
            manualHostIp = hostIp
            defaults.set(true, forKey: Keys.isBound)
            defaults.set(hostIp, forKey: Keys.boundHostIp)
            defaults.set(token, forKey: Keys.boundToken)
            isBound = true
            reconnectAttempt = 0
            connectionState = .connected
            statusDetail = "Ready"
            if pendingHangup == nil {
                errorBanner = nil
            }
            stopBrowser()
            if let task = webSocketTask {
                startHeartbeat(for: task, hostIp: hostIp)
            }
            if let pending = pendingHangup, Date().timeIntervalSince(pending.createdAt) < 30 {
                sendHangupEnvelope(pending)
                startHangupRetryLoop()
            }

        case "AUTH_ERROR":
            pendingPasscode = nil
            if isBound {
                unpairPhones()
            } else {
                connectionState = .wrongPasscode
                statusDetail = "Passcode did not match"
                errorBanner = env.message ?? "Wrong passcode. Check your Actual phone and try again."
            }

        case "HOST_STATUS":
            if let slots = env.simSlots, !slots.isEmpty {
                self.simSlots = slots
                if !slots.contains(where: { $0.slotIndex == selectedSimSlot && $0.ready }),
                   let readySlot = slots.first(where: \.ready) {
                    selectedSimSlot = readySlot.slotIndex
                }
            } else if let carrier = env.simCarrier {
                self.simSlots = [
                    SimSlotInfo(
                        slotIndex: 0,
                        label: "SIM 1",
                        carrier: carrier,
                        ready: env.simReady ?? true,
                        signalBars: (env.simReady ?? true) ? 4 : 0,
                        networkType: "LTE",
                        accountId: nil
                    )
                ]
            }

        case "CALL_STATE":
            let nextState = RemoteCallState(rawValue: env.state ?? "IDLE") ?? .idle
            let prevState = callState
            if let reqId = env.requestId, !reqId.isEmpty {
                activeRequestId = reqId
            }

            // If user already tapped hangup on iPhone and the Actual phone still reports an active call,
            // immediately re-send HANGUP instead of reviving the call screen.
            if let pending = pendingHangup,
               (nextState == .dialing || nextState == .ringing || nextState == .active),
               Date().timeIntervalSince(pending.createdAt) < 30 {
                sendHangupEnvelope(pending)
                return
            }

            endResetTask?.cancel()
            endResetTask = nil
            callState = nextState
            if let num = env.number, !num.isEmpty {
                activeNumber = num
            }

            if nextState == .dialing || nextState == .ringing || nextState == .active {
                if prevState == .idle || prevState == .ended || prevState == .failed {
                    currentCallRecorded = false
                }
                if nextState == .active && prevState != .active {
                    startCallTimer()
                }
            } else if nextState == .idle || nextState == .ended || nextState == .failed {
                clearPendingHangup()
                if !currentCallRecorded && !activeNumber.isEmpty && (prevState == .active || prevState == .dialing || prevState == .ringing) {
                    recordRecent(number: activeNumber, simSlot: selectedSimSlot, duration: callDurationSec)
                    currentCallRecorded = true
                }
                stopCallTimer()
                stopAudioBridge()
                muted = false
                speakerOn = false
                if nextState == .failed {
                    errorBanner = env.reason ?? "Call could not be completed."
                }
                if nextState == .idle {
                    callDurationSec = 0
                    activeNumber = ""
                    activeRequestId = nil
                } else {
                    endResetTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard let self else { return }
                            if self.callState == .ended || self.callState == .failed {
                                self.callState = .idle
                                self.callDurationSec = 0
                                self.activeNumber = ""
                                self.activeRequestId = nil
                            }
                        }
                    }
                }
            }

        case "AUDIO_START":
            guard pendingHangup == nil, isInCall else { return }
            if let token = activeSessionToken, let ip = discoveredHostIp {
                let rawPort = env.udpPort ?? Int(ActorConstants.udpPort)
                let udpPort = (rawPort > 0 && rawPort <= Int(UInt16.max)) ? UInt16(rawPort) : ActorConstants.udpPort
                stopAudioBridge()
                let bridge = IosUdpAudioBridge(
                    hostIp: ip,
                    port: udpPort,
                    sessionToken: token,
                    speakerOn: speakerOn,
                    muted: muted,
                    aecEnabled: aecEnabled
                )
                self.audioBridge = bridge
                bridge.start()
            }

        case "AUDIO_STOP":
            stopAudioBridge()

        case "SMS_RECEIVED":
            let from = env.from ?? "Message"
            let preview = env.preview ?? ""
            lastSms = "\(from): \(preview)"

        case "ERROR":
            errorBanner = env.message ?? "Unable to place call."
            if callState == .dialing {
                stopCallTimer()
                stopAudioBridge()
                callState = .idle
                callDurationSec = 0
                activeNumber = ""
                activeRequestId = nil
                muted = false
                speakerOn = false
            }

        default:
            break
        }
    }

    private func handleSocketClosed(task: URLSessionWebSocketTask?, hostIp: String) {
        if let task, task !== webSocketTask {
            return
        }
        let wasInCall = isInCall
        heartbeatTask?.cancel()
        heartbeatTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        stopAudioBridge()
        if callState != .idle {
            stopCallTimer()
            callState = .idle
            callDurationSec = 0
            muted = false
            speakerOn = false
        }
        guard isBound, let token = defaults.string(forKey: Keys.boundToken), !token.isEmpty else {
            if connectionState != .wrongPasscode {
                connectionState = discoveredHostIp != nil ? .foundNeedsPasscode : .disconnected
            }
            return
        }

        if wasInCall || pendingHangup != nil {
            errorBanner = "Connection dropped during call. Reconnecting to Actual phone..."
        }
        connectionState = .reconnecting
        statusDetail = "Reconnecting to Actual phone..."
        reconnectAttempt += 1
        let delaySec: Double = reconnectAttempt == 1 ? 0.5 : min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.isBound else { return }
                self.connectWebSocket(ip: hostIp, pin: nil, token: token)
            }
        }
    }

    func placeCall(_ rawNumber: String) {
        guard !isInCall else { return }
        let cleaned = EmergencyGuard.sanitize(rawNumber)
        guard !cleaned.isEmpty else {
            errorBanner = "Enter a phone number to call."
            return
        }
        if EmergencyGuard.isEmergencyNumber(cleaned) {
            errorBanner = "Emergency numbers (\(cleaned)) cannot be placed through relay. Use your iPhone emergency dialer directly."
            return
        }
        guard connectionState == .connected else {
            errorBanner = "Waiting for your Actual phone on Wi-Fi or Hotspot."
            return
        }
        clearPendingHangup()
        endResetTask?.cancel()
        endResetTask = nil
        errorBanner = nil
        muted = false
        speakerOn = false
        currentCallRecorded = false
        let reqId = UUID().uuidString
        activeRequestId = reqId
        activeNumber = cleaned
        callDurationSec = 0
        callState = .dialing
        sendEnvelope(
            SignalingEnvelope(
                type: "DIAL",
                deviceId: deviceId,
                token: activeSessionToken,
                sessionToken: activeSessionToken,
                number: cleaned,
                simSlot: selectedSimSlot,
                requestId: reqId,
                timestamp: Int64(Date().timeIntervalSince1970 * 1000)
            )
        )
    }

    func hangupCall() {
        let reqId = activeRequestId
        let num = activeNumber
        let slot = selectedSimSlot
        let dur = callDurationSec

        let pending = PendingHangup(
            requestId: reqId,
            number: num,
            simSlot: slot,
            reason: "user_hangup",
            createdAt: Date()
        )
        pendingHangup = pending
        sendHangupEnvelope(pending)
        startHangupRetryLoop()

        if !currentCallRecorded && !num.isEmpty {
            recordRecent(number: num, simSlot: slot, duration: dur)
            currentCallRecorded = true
        }
        endResetTask?.cancel()
        endResetTask = nil
        stopCallTimer()
        stopAudioBridge()
        muted = false
        speakerOn = false
        callState = .idle
        callDurationSec = 0
        activeNumber = ""
        activeRequestId = nil
    }

    private func sendHangupEnvelope(_ pending: PendingHangup) {
        let token = activeSessionToken ?? defaults.string(forKey: Keys.boundToken)
        let hostIp = discoveredHostIp ?? defaults.string(forKey: Keys.boundHostIp) ?? ""
        guard let task = webSocketTask, connectionState == .connected else {
            pendingHangup?.sendFailed = true
            errorBanner = "Couldn't reach Actual phone to end call. Reconnecting..."
            if isBound, !hostIp.isEmpty, let savedToken = defaults.string(forKey: Keys.boundToken), !savedToken.isEmpty, connectionState != .connecting {
                connectWebSocket(ip: hostIp, pin: nil, token: savedToken)
            }
            return
        }

        let envelope = SignalingEnvelope(
            type: "HANGUP",
            deviceId: deviceId,
            token: token,
            sessionToken: token,
            number: pending.number.isEmpty ? nil : pending.number,
            simSlot: pending.simSlot,
            requestId: pending.requestId,
            reason: pending.reason,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )
        sendEnvelope(envelope, on: task) { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                if error != nil {
                    self.pendingHangup?.sendFailed = true
                    self.errorBanner = "Couldn't reach Actual phone to end call. Retrying..."
                    self.handleSocketClosed(task: task, hostIp: hostIp)
                } else {
                    self.pendingHangup?.sendFailed = false
                    if let banner = self.errorBanner,
                       banner.contains("end call") || banner.contains("Connection dropped") {
                        self.errorBanner = nil
                    }
                }
            }
        }
    }

    private func startHangupRetryLoop() {
        hangupRetryTask?.cancel()
        hangupRetryTask = Task { [weak self] in
            let delaysMs: [UInt64] = [900, 1500, 2000, 2500]
            for delay in delaysMs {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, let pending = self.pendingHangup else { return }
                    if self.connectionState == .connected {
                        self.sendHangupEnvelope(pending)
                    }
                }
            }
            await MainActor.run {
                guard let self, let pending = self.pendingHangup else { return }
                if pending.sendFailed {
                    self.errorBanner = "Call may still be active on your Actual phone. Check Wi-Fi/Hotspot."
                }
                self.pendingHangup = nil
                self.hangupRetryTask = nil
            }
        }
    }

    private func clearPendingHangup() {
        hangupRetryTask?.cancel()
        hangupRetryTask = nil
        pendingHangup = nil
    }

    private func stopAudioBridge() {
        audioBridge?.stop()
        audioBridge = nil
    }

    func unpairPhones() {
        if isInCall {
            let pending = PendingHangup(
                requestId: activeRequestId,
                number: activeNumber,
                simSlot: selectedSimSlot,
                reason: "user_unpair",
                createdAt: Date()
            )
            sendHangupEnvelope(pending)
        }
        clearPendingHangup()
        endResetTask?.cancel()
        endResetTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        stopCallTimer()
        stopAudioBridge()
        stopBrowser()
        closeSocketOnly()
        defaults.set(false, forKey: Keys.isBound)
        defaults.removeObject(forKey: Keys.boundToken)
        isBound = false
        activeSessionToken = nil
        activeRequestId = nil
        activeNumber = ""
        callState = .idle
        callDurationSec = 0
        muted = false
        speakerOn = false
        currentCallRecorded = false
        errorBanner = nil
        startDiscovery()
    }

    private func sendEnvelope(
        _ envelope: SignalingEnvelope,
        on targetTask: URLSessionWebSocketTask? = nil,
        completion: ((Error?) -> Void)? = nil
    ) {
        guard let task = targetTask ?? webSocketTask,
              let data = try? JSONEncoder().encode(envelope),
              let json = String(data: data, encoding: .utf8) else {
            completion?(NSError(domain: "ActorClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebSocket unavailable"]))
            return
        }
        task.send(.string(json)) { error in
            completion?(error)
        }
    }

    private func startHeartbeat(for task: URLSessionWebSocketTask, hostIp: String) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            var seq: Int64 = 1
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, task === self.webSocketTask else { return }
                    self.sendEnvelope(
                        SignalingEnvelope(
                            type: "HEARTBEAT",
                            deviceId: self.deviceId,
                            seq: seq,
                            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
                        ),
                        on: task
                    ) { error in
                        if error != nil {
                            Task { @MainActor in
                                self.handleSocketClosed(task: task, hostIp: hostIp)
                            }
                        }
                    }
                    task.sendPing { error in
                        if error != nil {
                            Task { @MainActor in
                                self.handleSocketClosed(task: task, hostIp: hostIp)
                            }
                        }
                    }
                }
                seq += 1
            }
        }
    }

    private func startCallTimer() {
        durationTask?.cancel()
        callDurationSec = 0
        durationTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.callDurationSec += 1
                }
            }
        }
    }

    private func stopCallTimer() {
        durationTask?.cancel()
        durationTask = nil
    }

    private func closeSocketOnly() {
        heartbeatTask?.cancel()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }

    private func recordRecent(number: String, simSlot: Int, duration: Int) {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        let entry = RecentCallEntry(
            id: UUID().uuidString,
            number: number,
            simSlot: simSlot,
            durationSec: duration,
            timestamp: formatter.string(from: Date())
        )
        recents = [entry] + recents.prefix(24)
        if let encoded = try? JSONEncoder().encode(recents) {
            defaults.set(encoded, forKey: Keys.recents)
        }
    }

    nonisolated private static func cleanHostString(_ raw: String) -> String {
        raw.split(separator: "%").first.map(String.init) ?? raw
    }

    nonisolated private static func tcpProbe(ip: String, port: UInt16, timeoutMs: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!)
            let conn = NWConnection(to: endpoint, using: .tcp)
            final class Gate: @unchecked Sendable {
                var done = false
            }
            let gate = Gate()

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !gate.done {
                        gate.done = true
                        conn.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .cancelled:
                    if !gate.done {
                        gate.done = true
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                if !gate.done {
                    gate.done = true
                    conn.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    nonisolated private static func getLocalWiFiAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr {
            defer { freeifaddrs(ifaddr) }
            for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
                let interface = ptr.pointee
                let addrFamily = interface.ifa_addr.pointee.sa_family
                if addrFamily == UInt8(AF_INET) {
                    let name = String(cString: interface.ifa_name)
                    if name == "en0" || name == "bridge100" {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                        address = String(cString: hostname)
                        if name == "en0" { break }
                    }
                }
            }
        }
        return address
    }
}

final class IosUdpAudioBridge {
    private let connection: NWConnection
    private let cipher: UdpAudioCipher
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: ActorConstants.sampleRate, channels: 1, interleaved: true)!
    private var txSeq: UInt32 = 0
    private var isMuted: Bool
    private let aecEnabled: Bool
    private var running = false
    private let stateLock = NSLock()

    init(hostIp: String, port: UInt16, sessionToken: String, speakerOn: Bool, muted: Bool, aecEnabled: Bool) {
        let safePort = NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(rawValue: ActorConstants.udpPort)!
        self.connection = NWConnection(
            host: NWEndpoint.Host(hostIp),
            port: safePort,
            using: .udp
        )
        self.cipher = UdpAudioCipher(authToken: sessionToken)
        self.isMuted = muted
        self.aecEnabled = aecEnabled
        configureAudioSession(speakerOn: speakerOn)
    }

    deinit {
        stop()
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    func setMuted(_ muted: Bool) {
        stateLock.lock()
        self.isMuted = muted
        stateLock.unlock()
    }

    func setSpeaker(_ speakerOn: Bool) {
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(speakerOn ? .speaker : .none)
    }

    func start() {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        running = true
        stateLock.unlock()
        connection.start(queue: .global(qos: .userInteractive))

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)

        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(aecEnabled)
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0,
              inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: pcmFormat) else {
            stateLock.lock()
            running = false
            stateLock.unlock()
            connection.cancel()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            return
        }

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.stateLock.lock()
            let active = self.running && !self.isMuted
            self.stateLock.unlock()
            guard active, inputFormat.sampleRate > 0 else { return }
            let frameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * (ActorConstants.sampleRate / inputFormat.sampleRate)) + 16
            guard let converted = AVAudioPCMBuffer(pcmFormat: self.pcmFormat, frameCapacity: frameCapacity) else { return }
            var error: NSError?
            var consumed = false
            converter.convert(to: converted, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard error == nil, let ch = converted.int16ChannelData else { return }
            let data = Data(bytes: ch[0], count: Int(converted.frameLength) * 2)
            self.sendPcmData(data)
        }

        try? engine.start()
        playerNode.play()
        receiveNextPacket()
    }

    func stop() {
        stateLock.lock()
        if !running {
            stateLock.unlock()
            return
        }
        running = false
        stateLock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        engine.stop()
        connection.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func sendPcmData(_ data: Data) {
        var offset = 0
        while offset + ActorConstants.pcmBytesPerFrame <= data.count {
            let chunk = data.subdata(in: offset..<offset + ActorConstants.pcmBytesPerFrame)
            offset += ActorConstants.pcmBytesPerFrame
            stateLock.lock()
            txSeq &+= 1
            let seq = txSeq
            stateLock.unlock()
            let ts = UInt32(truncatingIfNeeded: UInt64(Date().timeIntervalSince1970 * 1000))
            if let packet = cipher.encryptFrame(pcmPayload: chunk, sequence: seq, timestampMs: ts) {
                connection.send(content: packet, completion: .contentProcessed { _ in })
            }
        }
    }

    private func receiveNextPacket() {
        guard isRunning() else { return }
        connection.receiveMessage { [weak self] data, _, _, _ in
            guard let self, self.isRunning() else { return }
            if let data, let (_, pcm) = self.cipher.decryptFrame(data), pcm.count >= 2 {
                let sampleCount = pcm.count / 2
                if let buffer = AVAudioPCMBuffer(pcmFormat: self.pcmFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                   let ch = buffer.int16ChannelData {
                    buffer.frameLength = AVAudioFrameCount(sampleCount)
                    pcm.withUnsafeBytes { rawPtr in
                        if let base = rawPtr.baseAddress {
                            memcpy(ch[0], base, sampleCount * 2)
                        }
                    }
                    self.playerNode.scheduleBuffer(buffer)
                }
            }
            self.receiveNextPacket()
        }
    }

    private func configureAudioSession(speakerOn: Bool) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        try? session.setPreferredSampleRate(ActorConstants.sampleRate)
        try? session.setPreferredIOBufferDuration(0.02)
        try? session.setActive(true)
        try? session.overrideOutputAudioPort(speakerOn ? .speaker : .none)
    }
}
