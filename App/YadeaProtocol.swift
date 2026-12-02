import Foundation

/// 雅迪仪表投屏协议。
///
/// 参数来源：1.0.5 定制版 `YadeaProtocol` 的 arm64 机器码静态分析
/// （控制 TCP 8888 / 图像 UDP 8889 / JPEG 分片 1434 / 命令字 / CRC16 0xA001）。
/// 帧结构：`YD` + 5 字节预留 + 大端 u32 长度 + 命令 + 负载 + 1 字节累加和 + `KJ`，
/// 其中长度字段 = 负载长度 + 1（含累加和），整帧长度 = 长度字段 + 15。
enum YadeaProtocol {
    static let controlPort: UInt16 = 8888
    static let videoPort: UInt16 = 8889
    static let chunkSize = 1434
    static let maximumPayload = 4096

    enum Command: UInt8 {
        case hello = 0x10
        case stop = 0x13
        case picture = 0x1A
        case heartbeat = 0x1F
        case screenInfo = 0x20
        case stopped = 0x23
        case status = 0x25
    }

    struct Message {
        let command: UInt8
        let payload: Data
    }

    static let magic = Data([0x59, 0x44])   // "YD"
    static let trailer = Data([0x4B, 0x4A]) // "KJ"

    /// CRC-16，反射多项式 0xA001，初值 0xFFFF（1.0.5 中用于整帧 JPEG 校验）。
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : (crc >> 1)
            }
        }
        return crc
    }

    static func bigEndian(_ value: UInt32) -> Data {
        var value = value.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    /// 组装一个控制帧。
    static func frame(_ command: Command, payload: Data = Data()) -> Data {
        var body = Data(capacity: payload.count + 16)
        body.append(contentsOf: magic)
        body.append(contentsOf: [UInt8](repeating: 0, count: 5))
        body.append(bigEndian(UInt32(payload.count + 1)))
        body.append(command.rawValue)
        body.append(payload)
        var checksum: UInt8 = 0
        for byte in body.dropFirst(2) { checksum &+= byte }
        body.append(checksum)
        body.append(contentsOf: trailer)
        return body
    }

    /// 从接收缓冲里取出完整帧；不完整时保留剩余字节等待下一次读取。
    static func takeMessages(from buffer: inout Data) -> [Message] {
        var messages: [Message] = []
        while buffer.count >= 15 {
            guard let start = buffer.firstIndex(of: 0x59) else {
                buffer.removeAll(keepingCapacity: true)
                return messages
            }
            let skipped = buffer.distance(from: buffer.startIndex, to: start)
            if skipped > 0 { buffer.removeFirst(skipped) }
            guard buffer.count >= 12 else { return messages }
            let head = [UInt8](buffer.prefix(12))
            guard head[1] == 0x44 else {
                buffer.removeFirst(1)
                continue
            }
            let length = (Int(head[7]) << 24) | (Int(head[8]) << 16) | (Int(head[9]) << 8) | Int(head[10])
            guard length > 0, length <= maximumPayload + 1 else {
                buffer.removeFirst(1)
                continue
            }
            let total = length + 15
            guard buffer.count >= total else { return messages }
            let bytes = [UInt8](buffer.prefix(total))
            buffer.removeFirst(total)
            let payload = Data(bytes[12..<(11 + length)])
            messages.append(Message(command: bytes[11], payload: payload))
        }
        return messages
    }

    /// 仪表握手上报的屏幕尺寸：大端 u16 宽 + 大端 u16 高。
    static func screenSize(from message: Message) -> (width: Int, height: Int)? {
        guard message.command == Command.screenInfo.rawValue, message.payload.count >= 4 else { return nil }
        let bytes = [UInt8](message.payload.prefix(4))
        let width = Int(bytes[0]) << 8 | Int(bytes[1])
        let height = Int(bytes[2]) << 8 | Int(bytes[3])
        guard width >= 160, height >= 120, width <= 4096, height <= 4096 else { return nil }
        return (width, height)
    }

    /// 心跳负载：年、月、日、时、分、秒。
    static func heartbeatPayload(date: Date = Date()) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let values = [
            UInt8(clamping: (parts.year ?? 2000) % 100),
            UInt8(clamping: parts.month ?? 1),
            UInt8(clamping: parts.day ?? 1),
            UInt8(clamping: parts.hour ?? 0),
            UInt8(clamping: parts.minute ?? 0),
            UInt8(clamping: parts.second ?? 0)
        ]
        return Data(values)
    }

    /// 单个图像包负载：crc16(2) + 本片长度(2, 大端) + 帧号(4, 大端) + 偏移(4, 大端) + 0xFFFFFFFF + JPEG 分片。
    static func picturePayload(sequence: UInt32, offset: Int, chunk: Data, crc: UInt16) -> Data {
        var payload = Data(capacity: chunk.count + 16)
        var crcLittleEndian = crc.littleEndian
        withUnsafeBytes(of: &crcLittleEndian) { payload.append(contentsOf: $0) }
        var lengthBigEndian = UInt16(clamping: chunk.count).bigEndian
        withUnsafeBytes(of: &lengthBigEndian) { payload.append(contentsOf: $0) }
        payload.append(bigEndian(sequence))
        payload.append(bigEndian(UInt32(offset)))
        payload.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])
        payload.append(chunk)
        return payload
    }

    static func picturePackets(sequence: UInt32, jpeg: Data) -> [Data] {
        let crc = crc16(jpeg)
        var packets: [Data] = []
        var offset = 0
        while offset < jpeg.count {
            let end = min(offset + chunkSize, jpeg.count)
            let chunk = jpeg.subdata(in: offset..<end)
            packets.append(frame(.picture, payload: picturePayload(sequence: sequence, offset: offset, chunk: chunk, crc: crc)))
            offset = end
        }
        if packets.isEmpty {
            packets.append(frame(.picture, payload: picturePayload(sequence: sequence, offset: 0, chunk: Data(), crc: crc)))
        }
        return packets
    }

    static func hex(_ data: Data, limit: Int = 32) -> String {
        data.prefix(limit).map { String(format: "%02X", Int($0)) }.joined(separator: " ")
    }
}
