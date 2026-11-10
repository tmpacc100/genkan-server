import Foundation

// BCP (Butler–device Control Protocol), design §4.2. One unix stream socket between genkand (client)
// and a provider: the Python sidecar for a real D340, or d340sim. Frames are
// `u32 length (big-endian) | u8 kind | payload`. Kind 1 = UTF-8 JSON, kind 2 = PCM talk block.

public enum BCPKind: UInt8, Sendable {
    case json = 1
    case pcm = 2
}

/// A talk audio block: s16le mono at the TalkAbility sample rate.
public struct PCMBlock: Sendable, Equatable {
    public var seq: UInt32
    public var samples: [Int16]

    public init(seq: UInt32, samples: [Int16]) {
        self.seq = seq
        self.samples = samples
    }
}

/// Talk format announced by the provider (from TalkAbility on a real device).
public struct TalkFormat: Codable, Sendable, Equatable {
    public var sampleRate: Int
    public var samplesPerBlock: Int

    public init(sampleRate: Int = 16000, samplesPerBlock: Int = 1025) {
        self.sampleRate = sampleRate
        self.samplesPerBlock = samplesPerBlock
    }

    public var blockDuration: Double { Double(samplesPerBlock) / Double(sampleRate) }
}

/// JSON message envelope. Fields are optional so one type covers every message.
public struct BCPMessage: Codable, Sendable, Equatable {
    public var type: String
    public var id: Int?
    public var re: Int?
    public var error: String?
    // hello
    public var proto: Int?
    public var provider: String?
    public var model: String?
    public var firmVer: String?
    public var simulated: Bool?
    public var talk: TalkFormat?
    // edges
    public var kind: String?
    public var on: Bool?
    // device.wifi
    public var signal: Int?
    public var providerSeq: Int?
    // talk
    public var session: Int?
    public var seq: UInt32?
    public var rttMs: Int?
    public var reopen: Bool?
    public var drain: Bool?
    public var acked: Bool?
    public var cutSample: Int?
    // annotations / oracle (test hooks)
    public var sentenceId: String?
    public var fromSeq: UInt32?
    public var toSeq: UInt32?
    public var text: String?
    public var charSampleOffsets: [Int]?
    public var confidence: Double?
    public var final: Bool?
    // quick replies
    public var fileId: Int?

    public init(type: String) { self.type = type }
}

/// Encodes and decodes BCP frames.
public enum BCPFrame {
    public static func encode(_ message: BCPMessage) -> Data {
        let json = (try? JSONEncoder().encode(message)) ?? Data("{}".utf8)
        return frame(.json, json)
    }

    public static func encode(_ block: PCMBlock) -> Data {
        var payload = Data(capacity: 6 + block.samples.count * 2)
        var seq = block.seq.bigEndian
        withUnsafeBytes(of: &seq) { payload.append(contentsOf: $0) }
        var count = UInt16(block.samples.count).bigEndian
        withUnsafeBytes(of: &count) { payload.append(contentsOf: $0) }
        block.samples.withUnsafeBufferPointer { buf in
            for s in buf {
                var le = s.littleEndian
                withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
            }
        }
        return frame(.pcm, payload)
    }

    static func frame(_ kind: BCPKind, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 5)
        var len = UInt32(payload.count + 1).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(kind.rawValue)
        out.append(payload)
        return out
    }

    public enum Decoded: Sendable, Equatable {
        case message(BCPMessage)
        case block(PCMBlock)
    }

    /// Incremental decoder: feed bytes, take complete frames.
    public struct Decoder: Sendable {
        private var buffer = Data()
        public init() {}

        public mutating func feed(_ data: Data) -> [Decoded] {
            buffer.append(data)
            var out: [Decoded] = []
            while buffer.count >= 5 {
                let b = [UInt8](buffer.prefix(4))
                let len = Int(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
                guard len >= 1, len < 8_000_000 else { buffer.removeAll(); break }
                guard buffer.count >= 4 + len else { break }
                let start = buffer.startIndex
                let kind = buffer[start + 4]
                let payload = buffer.subdata(in: (start + 5)..<(start + 4 + len))
                buffer.removeSubrange(start..<(start + 4 + len))
                switch BCPKind(rawValue: kind) {
                case .json:
                    if let m = try? JSONDecoder().decode(BCPMessage.self, from: payload) { out.append(.message(m)) }
                case .pcm:
                    if let block = Self.decodeBlock(payload) { out.append(.block(block)) }
                case nil:
                    break
                }
            }
            return out
        }

        static func decodeBlock(_ p: Data) -> PCMBlock? {
            guard p.count >= 6 else { return nil }
            let bytes = [UInt8](p)
            let seq = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
            let count = Int(UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
            guard p.count >= 6 + count * 2 else { return nil }
            var samples = [Int16](repeating: 0, count: count)
            for i in 0..<count {
                samples[i] = Int16(bitPattern: UInt16(bytes[6 + 2 * i]) | UInt16(bytes[7 + 2 * i]) << 8)
            }
            return PCMBlock(seq: seq, samples: samples)
        }
    }
}
