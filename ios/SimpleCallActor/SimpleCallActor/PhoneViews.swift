import SwiftUI
import UIKit

struct ActorRootView: View {
    @ObservedObject var client: ActorClient
    @State private var selectedTab: Int = 0
    @State private var dialNumber: String = ""

    var body: some View {
        if client.isInCall {
            IosInCallScreen(client: client)
        } else if !client.isBound {
            IosPairingScreen(client: client)
        } else {
            TabView(selection: $selectedTab) {
                IosKeypadView(client: client, dialNumber: $dialNumber)
                    .tabItem {
                        Image(systemName: "circle.grid.3x3.fill")
                        Text("Keypad")
                    }
                    .tag(0)

                IosRecentsView(client: client) { number, slot in
                    client.selectSimSlot(slot)
                    dialNumber = number
                    client.placeCall(number)
                }
                .tabItem {
                    Image(systemName: "clock.fill")
                    Text("Recents")
                }
                .tag(1)

                IosSettingsView(client: client)
                    .tabItem {
                        Image(systemName: "gearshape.fill")
                        Text("Settings")
                    }
                    .tag(2)
            }
            .tint(Color(red: 0.20, green: 0.78, blue: 0.35))
        }
    }
}

struct AndroidSignalBarsView: View {
    let bars: Int
    let networkType: String
    let activeColor: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            if !networkType.isEmpty {
                Text(networkType)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(bars > 0 ? activeColor : Color.gray.opacity(0.6))
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(1...4, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(level <= bars ? activeColor : Color.gray.opacity(0.28))
                        .frame(width: 3, height: CGFloat(4 + level * 3))
                }
            }
            .frame(height: 16, alignment: .bottom)
        }
    }
}

struct IosPairingScreen: View {
    @ObservedObject var client: ActorClient
    @State private var passcode = ""
    @State private var showManualIp = false

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Connect to Actual Phone")
                            .font(.title.bold())
                        Text(client.statusDetail)
                            .font(.subheadline)
                            .foregroundColor(client.connectionState == .foundNeedsPasscode ? .green : .secondary)
                    }

                    if let error = client.errorBanner {
                        Text(error)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08))
                            .cornerRadius(12)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        Text("Enter the 6-digit passcode shown on your Actual phone over Wi-Fi or Hotspot. You only need to do this once.")
                            .font(.footnote)
                            .foregroundColor(.secondary)

                        TextField("000000", text: $passcode)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 28, weight: .semibold, design: .monospaced))
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(14)
                            .onChange(of: passcode) { newValue in
                                passcode = String(newValue.filter(\.isNumber).prefix(6))
                            }

                        Button {
                            client.submitPasscode(passcode)
                        } label: {
                            Text("Bind Phones")
                                .font(.headline)
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color(red: 0.20, green: 0.78, blue: 0.35))
                                .cornerRadius(14)
                        }

                        Button {
                            client.startDiscovery()
                        } label: {
                            Text("Search Wi-Fi / Hotspot Again")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(18)
                    .background(Color(.systemBackground))
                    .cornerRadius(18)
                    .shadow(color: .black.opacity(0.05), radius: 8, y: 2)

                    DisclosureGroup("Actual Phone Address (Optional)", isExpanded: $showManualIp) {
                        VStack(spacing: 10) {
                            TextField("192.168.43.1", text: $client.manualHostIp)
                                .keyboardType(.decimalPad)
                                .textFieldStyle(.roundedBorder)
                            Button("Connect to Address") {
                                client.connectWithManualIp(client.manualHostIp)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 8)
                    }
                    .font(.footnote)
                }
                .padding(24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Phone")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct IosKeypadView: View {
    @ObservedObject var client: ActorClient
    @Binding var dialNumber: String

    private let rows: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(client.simSlots) { sim in
                    let selected = sim.slotIndex == client.selectedSimSlot
                    Button {
                        client.selectSimSlot(sim.slotIndex)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sim.label)
                                    .font(.caption.bold())
                                    .foregroundColor(selected ? Color(red: 0.08, green: 0.50, blue: 0.24) : .primary)
                                Text(sim.carrier)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .foregroundColor(sim.ready ? .secondary : .gray)
                            }
                            Spacer()
                            AndroidSignalBarsView(
                                bars: sim.signalBars,
                                networkType: sim.networkType ?? "",
                                activeColor: sim.ready ? (selected ? Color(red: 0.20, green: 0.78, blue: 0.35) : .primary) : .gray
                            )
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(selected ? Color(red: 0.92, green: 0.99, blue: 0.95) : Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(selected ? Color(red: 0.20, green: 0.78, blue: 0.35) : Color.clear, lineWidth: 1.5)
                        )
                        .cornerRadius(12)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)

            if client.connectionState != .connected {
                Text(client.statusDetail)
                    .font(.caption)
                    .foregroundColor(.orange)
            } else if let sms = client.lastSms {
                Text("Message · \(sms)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
            }

            if let error = client.errorBanner {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 16)
            }

            Spacer(minLength: 4)

            Text(dialNumber)
                .font(.system(size: dialNumber.count > 12 ? 28 : 36, weight: .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(height: 52)
                .padding(.horizontal, 24)

            Text("Calling via \(selectedSimLabel)")
                .font(.caption2)
                .foregroundColor(.secondary)

            Spacer(minLength: 4)

            VStack(spacing: 14) {
                ForEach(0..<rows.count, id: \.self) { rowIdx in
                    HStack(spacing: 22) {
                        ForEach(rows[rowIdx], id: \.0) { digit, letters in
                            Button {
                                client.errorBanner = nil
                                dialNumber += digit
                            } label: {
                                VStack(spacing: 0) {
                                    Text(digit)
                                        .font(.system(size: 32, weight: .regular))
                                        .foregroundColor(.black)
                                    if !letters.isEmpty {
                                        Text(letters)
                                            .font(.system(size: 9, weight: .bold))
                                            .tracking(1.4)
                                            .foregroundColor(Color(.darkGray))
                                    }
                                }
                                .frame(width: 78, height: 78)
                                .background(Color(red: 0.90, green: 0.90, blue: 0.92))
                                .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(spacing: 22) {
                Color.clear.frame(width: 78, height: 78)

                Button {
                    client.placeCall(dialNumber)
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 30))
                        .foregroundColor(.white)
                        .frame(width: 78, height: 78)
                        .background(Color(red: 0.20, green: 0.78, blue: 0.35))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(client.isInCall)
                .accessibilityLabel("Call")

                Button {
                    if !dialNumber.isEmpty {
                        dialNumber.removeLast()
                    }
                } label: {
                    Image(systemName: "delete.left.fill")
                        .font(.system(size: 22))
                        .foregroundColor(Color(.systemGray))
                        .frame(width: 78, height: 78)
                }
                .buttonStyle(.plain)
                .opacity(dialNumber.isEmpty ? 0.25 : 1.0)
                .accessibilityLabel("Delete digit")
            }
            .padding(.bottom, 12)
        }
        .background(Color.white)
    }

    private var selectedSimLabel: String {
        if let sim = client.simSlots.first(where: { $0.slotIndex == client.selectedSimSlot }) {
            return "\(sim.label) · \(sim.carrier)"
        }
        return "SIM \(client.selectedSimSlot + 1)"
    }
}

struct IosInCallScreen: View {
    @ObservedObject var client: ActorClient

    var body: some View {
        VStack {
            VStack(spacing: 6) {
                Text("SIM \(client.selectedSimSlot + 1)")
                    .font(.caption.weight(.medium))
                    .foregroundColor(Color(white: 0.68))
                Text(client.activeNumber)
                    .font(.system(size: 34, weight: .regular))
                    .foregroundColor(.white)
                Text(statusText)
                    .font(.system(size: 17))
                    .foregroundColor(Color(white: 0.68))
            }
            .padding(.top, 56)

            Spacer()

            HStack(spacing: 42) {
                VStack(spacing: 8) {
                    Button {
                        client.toggleMute()
                    } label: {
                        Image(systemName: client.muted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 26))
                            .foregroundColor(client.muted ? .black : .white)
                            .frame(width: 74, height: 74)
                            .background(client.muted ? Color.white : Color(white: 0.22))
                            .clipShape(Circle())
                    }
                    Text("mute")
                        .font(.caption)
                        .foregroundColor(.white)
                }

                VStack(spacing: 8) {
                    Button {
                        client.toggleSpeaker()
                    } label: {
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.system(size: 26))
                            .foregroundColor(client.speakerOn ? .black : .white)
                            .frame(width: 74, height: 74)
                            .background(client.speakerOn ? Color.white : Color(white: 0.22))
                            .clipShape(Circle())
                    }
                    Text("speaker")
                        .font(.caption)
                        .foregroundColor(.white)
                }
            }

            Spacer()

            Button {
                client.hangupCall()
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 30))
                    .foregroundColor(.white)
                    .frame(width: 78, height: 78)
                    .background(Color(red: 1.0, green: 0.23, blue: 0.19))
                    .clipShape(Circle())
            }
            .accessibilityLabel("End call")
            .padding(.bottom, 46)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12).ignoresSafeArea())
    }

    private var statusText: String {
        switch client.callState {
        case .dialing:
            return "calling..."
        case .ringing:
            return "ringing..."
        case .active:
            let mins = client.callDurationSec / 60
            let secs = client.callDurationSec % 60
            return String(format: "%02d:%02d", mins, secs)
        default:
            return "call ended"
        }
    }
}

struct IosRecentsView: View {
    @ObservedObject var client: ActorClient
    let onRedial: (String, Int) -> Void

    var body: some View {
        NavigationView {
            List {
                if client.recents.isEmpty {
                    Text("No Recent Calls")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(client.recents) { entry in
                        Button {
                            onRedial(entry.number, entry.simSlot)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.number)
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    Text("SIM \(entry.simSlot + 1) · \(entry.durationSec)s · \(entry.timestamp)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "phone.fill")
                                    .foregroundColor(Color(red: 0.20, green: 0.78, blue: 0.35))
                            }
                        }
                    }
                }
            }
            .navigationTitle("Recents")
        }
    }
}

struct IosSettingsView: View {
    @ObservedObject var client: ActorClient

    var body: some View {
        NavigationView {
            Form {
                Section("Paired Actual Phone") {
                    Text(client.connectionState == .connected ? "Connected and ready for calls." : client.statusDetail)
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    Button("Check Connection") {
                        client.startDiscovery()
                    }

                    Button("Unpair & Enter Different Passcode", role: .destructive) {
                        client.unpairPhones()
                    }
                }

                Section("Call Audio") {
                    Toggle("Reduce Voice Echo", isOn: Binding(
                        get: { client.aecEnabled },
                        set: { client.toggleAec($0) }
                    ))
                }

                Section("About") {
                    LabeledContent("Role", value: "Actor (iPhone)")
                    LabeledContent("Actual Phone", value: client.discoveredHostIp ?? "Searching...")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
