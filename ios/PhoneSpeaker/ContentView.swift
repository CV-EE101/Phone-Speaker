import SwiftUI

struct ContentView: View {
    @StateObject private var client = StreamClient()
    @AppStorage("lastHost") private var host = ""
    @State private var discovered: [DiscoveredServer] = []
    @State private var isScanning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    StatusRow(status: client.status,
                              serverName: client.serverName,
                              stream: client.streamDescription)
                }

                if client.isActive {
                    Section("Playing") {
                        LabeledContent("Buffer", value: "\(client.bufferMilliseconds) ms")
                        LabeledContent("Dropped packets", value: "\(client.droppedPackets)")
                        LabeledContent("Underruns", value: "\(client.underruns)")

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Buffer size")
                            Picker("Buffer size", selection: $client.bufferSize) {
                                ForEach(StreamClient.BufferSize.allCases) { size in
                                    Text(size.label).tag(size)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Volume")
                            HStack(spacing: 10) {
                                Image(systemName: "speaker.fill")
                                    .foregroundStyle(.secondary)
                                Slider(value: $client.volume, in: 0...1)
                                Image(systemName: "speaker.wave.3.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Section {
                        Button("Disconnect", role: .destructive) {
                            client.disconnect()
                        }
                    }
                } else {
                    Section {
                        TextField("192.168.1.20", text: $host)
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())

                        Button("Connect") {
                            client.connect(to: host)
                        }
                        .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
                    } header: {
                        Text("Your PC")
                    } footer: {
                        Text("The server window prints this address when it starts. "
                             + "Your phone and PC have to be on the same Wi-Fi.")
                    }

                    Section("Found nearby") {
                        if discovered.isEmpty {
                            Text(isScanning ? "Looking…" : "Nothing yet")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(discovered) { server in
                                Button {
                                    host = server.address
                                    client.connect(to: server.address)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(server.name)
                                        Text(server.address)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        Button {
                            scan()
                        } label: {
                            HStack {
                                Text("Scan the network")
                                if isScanning {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isScanning)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(versionLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
            .navigationTitle("PhoneSpeaker")
        }
        .onAppear(perform: scan)
    }

    private var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (build \(build))"
    }

    private func scan() {
        guard !isScanning, !client.isActive else { return }
        isScanning = true
        Discovery.scan { servers in
            discovered = servers
            isScanning = false
        }
    }
}

private struct StatusRow: View {
    let status: StreamClient.Status
    let serverName: String
    let stream: String

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.headline)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var color: Color {
        switch status {
        case .idle: return .secondary
        case .connecting: return .orange
        case .playing: return .green
        case .failed: return .red
        }
    }

    private var headline: String {
        switch status {
        case .idle: return "Not connected"
        case .connecting: return "Connecting"
        case .playing: return serverName.isEmpty ? "Playing" : serverName
        case .failed: return "Couldn't connect"
        }
    }

    private var detail: String {
        switch status {
        case .idle: return "Pick a PC below to start."
        case .connecting: return "Waiting for the server to answer."
        case .playing: return stream
        case .failed(let reason): return reason
        }
    }
}

#Preview {
    ContentView()
}
