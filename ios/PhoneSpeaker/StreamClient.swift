import Foundation
import Network

struct ServerInfo: Decodable {
    let name: String
    let rate: Int
    let channels: Int
}

/// Talks to the Windows server over UDP and drives playback.
final class StreamClient: ObservableObject, @unchecked Sendable {

    enum BufferSize: String, CaseIterable, Identifiable {
        case low, normal, safe

        var id: String { return rawValue }

        var label: String {
            switch self {
            case .low: return "Low"
            case .normal: return "Normal"
            case .safe: return "Safe"
            }
        }

        var seconds: Double {
            switch self {
            case .low: return 0.08
            case .normal: return 0.16
            case .safe: return 0.28
            }
        }
    }

    enum Status: Equatable {
        case idle
        case connecting
        case playing
        case failed(String)
    }

    static let port: UInt16 = 43117

    private static let audioMagic = Data("PSPA".utf8)
    private static let controlMagic = Data("PSPC".utf8)
    private static let headerSize = 16

    @Published private(set) var status: Status = .idle
    @Published private(set) var serverName = ""
    @Published private(set) var bufferMilliseconds = 0
    @Published private(set) var droppedPackets = 0
    @Published private(set) var underruns = 0
    @Published private(set) var streamDescription = ""
    @Published var volume: Float = 1.0 {
        didSet { engine.volume = volume }
    }
    @Published var bufferSize: BufferSize = .normal {
        didSet {
            guard bufferSize != oldValue else { return }
            let seconds = bufferSize.seconds
            queue.async {
                self.targetSeconds = seconds
                // The next audio packet restarts playback at the new size.
                self.engine.stop()
                self.expectedSequence = nil
            }
        }
    }

    var isActive: Bool {
        status == .connecting || status == .playing
    }

    private let engine = AudioEngine()
    private let queue = DispatchQueue(label: "PhoneSpeaker.network")
    private var connection: NWConnection?
    private var keepaliveTimer: DispatchSourceTimer?
    private var meterTimer: DispatchSourceTimer?
    private var expectedSequence: UInt32?
    private var isReady = false
    private var targetSeconds = BufferSize.normal.seconds

    // MARK: - Connection

    func connect(to host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let port = NWEndpoint.Port(rawValue: Self.port) else {
            publish { $0.status = .failed("Enter your PC's address first.") }
            return
        }

        disconnect(silently: true)
        publish {
            $0.status = .connecting
            $0.droppedPackets = 0
            $0.underruns = 0
            $0.serverName = ""
            $0.streamDescription = ""
        }

        let connection = NWConnection(host: NWEndpoint.Host(trimmed), port: port, using: .udp)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.sendControl("SUBS")
                self.receiveNext(on: connection)
                self.startTimers()
            case .failed(let error):
                self.isReady = false
                self.publish { $0.status = .failed(error.localizedDescription) }
                self.disconnect(silently: true)
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func disconnect(silently: Bool = false) {
        if isReady {
            sendControl("BYE ")
        }
        isReady = false
        keepaliveTimer?.cancel(); keepaliveTimer = nil
        meterTimer?.cancel(); meterTimer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        expectedSequence = nil
        engine.stop()

        if !silently {
            publish {
                $0.status = .idle
                $0.bufferMilliseconds = 0
                $0.streamDescription = ""
            }
        }
    }

    // MARK: - Timers

    private func startTimers() {
        let keepalive = DispatchSource.makeTimerSource(queue: queue)
        keepalive.schedule(deadline: .now() + 2, repeating: 2)
        keepalive.setEventHandler { [weak self] in self?.sendControl("SUBS") }
        keepalive.resume()
        keepaliveTimer = keepalive

        let meter = DispatchSource.makeTimerSource(queue: queue)
        meter.schedule(deadline: .now() + 0.3, repeating: 0.3)
        meter.setEventHandler { [weak self] in
            guard let self else { return }
            let ms = Int(self.engine.bufferedMilliseconds.rounded())
            let dry = self.engine.underruns
            self.publish {
                $0.bufferMilliseconds = ms
                $0.underruns = dry
            }
        }
        meter.resume()
        meterTimer = meter
    }

    private func sendControl(_ kind: String) {
        guard let connection else { return }
        connection.send(content: Self.controlMagic + Data(kind.utf8),
                        completion: .idempotent)
    }

    // MARK: - Receiving

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handle(data)
            }
            if error == nil, self.isReady {
                self.receiveNext(on: connection)
            }
        }
    }

    private func handle(_ packet: Data) {
        guard packet.count >= 8 else { return }
        let magic = packet.prefix(4)
        if magic == Self.audioMagic {
            handleAudio(packet)
        } else if magic == Self.controlMagic {
            handleControl(packet)
        }
    }

    private func handleControl(_ packet: Data) {
        let kind = packet.subdata(in: 4..<8)
        guard kind == Data("ACKS".utf8) || kind == Data("INFO".utf8) else { return }
        guard let info = try? JSONDecoder().decode(
            ServerInfo.self, from: packet.subdata(in: 8..<packet.count)
        ) else { return }

        publish { $0.serverName = info.name }
        beginPlayback(rate: Double(info.rate), channels: info.channels)
    }

    private func handleAudio(_ packet: Data) {
        guard packet.count > Self.headerSize else { return }

        let (channels, rate, sequence) = packet.withUnsafeBytes { raw -> (Int, UInt32, UInt32) in
            (
                Int(raw[6]),
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            )
        }
        guard channels >= 1, rate >= 8_000, rate <= 192_000 else { return }

        beginPlayback(rate: Double(rate), channels: channels)
        guard engine.isRunning else { return }

        let payload = packet.subdata(in: Self.headerSize..<packet.count)
        let samplesPerPacket = payload.count / MemoryLayout<Int16>.size

        if let expected = expectedSequence {
            // Sequence numbers wrap, so compare as a signed distance. Treating
            // this as unsigned makes a late packet look like a gap of four
            // billion, which used to trigger a full buffer flush.
            let delta = Int32(bitPattern: sequence &- expected)

            if delta < 0 {
                // Arrived late or duplicated. Playing it now would put audio
                // out of order, so drop it and leave our expectation alone.
                publish { $0.droppedPackets += 1 }
                return
            }
            if delta > 0 {
                if delta < 200 {
                    engine.fillGap(samples: Int(delta) * samplesPerPacket)
                    publish { $0.droppedPackets += Int(delta) }
                } else {
                    engine.flush()   // A jump this large means the server restarted.
                }
            }
        }
        expectedSequence = sequence &+ 1

        engine.enqueue(pcm16: payload)
    }

    private func beginPlayback(rate: Double, channels: Int) {
        guard !engine.isRunning else { return }
        do {
            try engine.start(sampleRate: rate, channels: channels,
                             targetSeconds: targetSeconds)
            engine.volume = volume
            let label = "\(Int(rate) / 1000) kHz · \(channels == 1 ? "mono" : "stereo")"
            publish {
                $0.status = .playing
                $0.streamDescription = label
            }
        } catch {
            publish { $0.status = .failed(error.localizedDescription) }
        }
    }

    // MARK: - Helpers

    private func publish(_ change: @escaping (StreamClient) -> Void) {
        DispatchQueue.main.async { change(self) }
    }
}
