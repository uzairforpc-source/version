import Foundation
import CryptoKit

enum ActorConstants {
    static let wsPort: UInt16 = 47800
    static let udpPort: UInt16 = 47804
    static let mdnsServiceType = "_trrn._tcp"
    static let protocolVersion = 1
    static let sampleRate: Double = 16000
    static let frameDurationMs: Int = 20
    static let samplesPerFrame: Int = 320
    static let pcmBytesPerFrame: Int = 640
    static let udpMagic: UInt16 = 0x5452 // "TR"
    static let udpHeaderSize: Int = 12
    static let gcmNonceSize: Int = 12
    static let gcmTagSize: Int = 16
}

enum RemoteCallState: String, Codable {
    case idle = "IDLE"
    case dialing = "DIALING"
    case ringing = "RINGING"
    case active = "ACTIVE"
    case ended = "ENDED"
    case failed = "FAILED"
}

enum ActorConnectionState: Equatable {
    case disconnected
    case searching
    case foundNeedsPasscode
    case connecting
    case connected
    case reconnecting
    case wrongPasscode
}

struct SimSlotInfo: Codable, Identifiable, Equatable {
    var id: Int { slotIndex }
    let slotIndex: Int
    let label: String
    let carrier: String
    let ready: Bool
    let signalBars: Int // 0..4 Android signal bars
    let networkType: String?
    let accountId: String?

    static let defaults: [SimSlotInfo] = [
        SimSlotInfo(slotIndex: 0, label: "SIM 1", carrier: "SIM 1", ready: true, signalBars: 4, networkType: "LTE", accountId: nil),
        SimSlotInfo(slotIndex: 1, label: "SIM 2", carrier: "No SIM", ready: false, signalBars: 0, networkType: "", accountId: nil)
    ]
}

struct RecentCallEntry: Codable, Identifiable, Equatable {
    let id: String
    let number: String
    let simSlot: Int
    let durationSec: Int
    let timestamp: String
}

struct SignalingEnvelope: Codable {
    var type: String
    var protocolVersion: Int? = ActorConstants.protocolVersion
    var deviceId: String? = nil
    var deviceName: String? = nil
    var role: String? = nil
    var token: String? = nil
    var pin: String? = nil
    var sessionToken: String? = nil
    var number: String? = nil
    var simSlot: Int? = nil
    var requestId: String? = nil
    var state: String? = nil
    var reason: String? = nil
    var code: String? = nil
    var message: String? = nil
    var udpPort: Int? = nil
    var sampleRate: Int? = nil
    var channels: Int? = nil
    var frameDurationMs: Int? = nil
    var encrypted: Bool? = nil
    var seq: Int64? = nil
    var timestamp: Int64? = nil
    var from: String? = nil
    var preview: String? = nil
    var simReady: Bool? = nil
    var simCarrier: String? = nil
    var simSlots: [SimSlotInfo]? = nil
    var activeSimSlot: Int? = nil
    var rootGranted: Bool? = nil
    var captureAudioOutput: Bool? = nil
    var modifyAudioRouting: Bool? = nil
    var audioHalStatus: String? = nil
    var audioDiagnostic: String? = nil
    var localIp: String? = nil
    var connectedTerminals: Int? = nil
    var activeNumber: String? = nil
}

enum EmergencyGuard {
    private static let emergencyNumbers: Set<String> = [
        "911", "112", "999", "000", "110", "111", "118", "119",
        "100", "101", "102", "103", "104", "108", "190", "192", "193",
        "995", "997", "998"
    ]

    static func sanitize(_ raw: String) -> String {
        raw.filter { "0123456789+*#".contains($0) }
    }

    static func isEmergencyNumber(_ raw: String) -> Bool {
        let digits = raw.filter(\.isNumber)
        guard !digits.isEmpty else { return false }
        if emergencyNumbers.contains(digits) { return true }
        if digits.count <= 5 && (digits.hasSuffix("911") || digits.hasSuffix("112") || digits.hasSuffix("999")) {
            let prefix = String(digits.dropLast(3))
            return ["", "0", "1", "9", "01", "00"].contains(prefix)
        }
        return false
    }
}

final class UdpAudioCipher {
    private let key: SymmetricKey

    init(authToken: String) {
        let hash = SHA256.hash(data: Data(authToken.utf8))
        self.key = SymmetricKey(data: hash)
    }

    func encryptFrame(pcmPayload: Data, sequence: UInt32, timestampMs: UInt32) -> Data? {
        var header = Data(capacity: ActorConstants.udpHeaderSize)
        var magicBE = ActorConstants.udpMagic.bigEndian
        var seqBE = sequence.bigEndian
        var tsBE = timestampMs.bigEndian
        header.append(Data(bytes: &magicBE, count: 2))
        header.append(UInt8(ActorConstants.protocolVersion))
        header.append(0x01)
        header.append(Data(bytes: &seqBE, count: 4))
        header.append(Data(bytes: &tsBE, count: 4))

        let nonce = AES.GCM.Nonce()
        guard let sealed = try? AES.GCM.seal(pcmPayload, using: key, nonce: nonce, authenticating: header) else {
            return nil
        }

        var packet = Data(capacity: ActorConstants.udpHeaderSize + ActorConstants.gcmNonceSize + sealed.ciphertext.count + ActorConstants.gcmTagSize)
        packet.append(header)
        packet.append(contentsOf: nonce)
        packet.append(sealed.ciphertext)
        packet.append(sealed.tag)
        return packet
    }

    func decryptFrame(_ packet: Data) -> (UInt32, Data)? {
        let data = packet.startIndex == 0 ? packet : Data(packet)
        let minLength = ActorConstants.udpHeaderSize + ActorConstants.gcmNonceSize + ActorConstants.gcmTagSize
        guard data.count >= minLength else { return nil }

        let magic = (UInt16(data[0]) << 8) | UInt16(data[1])
        let version = Int(data[2])
        let flags = data[3]
        guard magic == ActorConstants.udpMagic, version == ActorConstants.protocolVersion else { return nil }

        let sequence = (UInt32(data[4]) << 24) | (UInt32(data[5]) << 16) | (UInt32(data[6]) << 8) | UInt32(data[7])
        if (flags & 0x01) == 0 {
            return (sequence, data.subdata(in: ActorConstants.udpHeaderSize..<data.count))
        }

        let header = data.subdata(in: 0..<ActorConstants.udpHeaderSize)
        let nonceStart = ActorConstants.udpHeaderSize
        let nonceEnd = nonceStart + ActorConstants.gcmNonceSize
        let tagStart = data.count - ActorConstants.gcmTagSize
        guard tagStart > nonceEnd else { return nil }

        let nonceData = data.subdata(in: nonceStart..<nonceEnd)
        let ciphertext = data.subdata(in: nonceEnd..<tagStart)
        let tag = data.subdata(in: tagStart..<data.count)

        guard
            let nonce = try? AES.GCM.Nonce(data: nonceData),
            let sealedBox = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
            let plaintext = try? AES.GCM.open(sealedBox, using: key, authenticating: header)
        else {
            return nil
        }

        return (sequence, plaintext)
    }
}
