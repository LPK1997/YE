import Foundation

/// 闆呰开浠〃鎶曞睆鍗忚銆?///
/// 鍙傛暟鏉ユ簮锛?.0.5 瀹氬埗鐗?`YadeaProtocol` 鐨?arm64 鏈哄櫒鐮侀潤鎬佸垎鏋?/// 锛堟帶鍒?TCP 8888 / 鍥惧儚 UDP 8889 / JPEG 鍒嗙墖 1434 / 鍛戒护瀛?/ CRC16 0xA001锛夈€?/// 甯х粨鏋勶細`YD` + 5 瀛楄妭棰勭暀 + 澶х u32 闀垮害 + 鍛戒护 + 璐熻浇 + 1 瀛楄妭绱姞鍜?+ `KJ`锛?/// 鍏朵腑闀垮害瀛楁 = 璐熻浇闀垮害 + 1锛堝惈绱姞鍜岋級锛屾暣甯ч暱搴?= 闀垮害瀛楁 + 15銆?enum YadeaProtocol {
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

    /// CRC-16锛屽弽灏勫椤瑰紡 0xA001锛屽垵鍊?0xFFFF锛?.0.5 涓敤浜庢暣甯?JPEG 鏍￠獙锛夈€?    static func crc16(_ data: Data) -> UInt16 {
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

    /// 缁勮涓€涓帶鍒跺抚銆?    static func frame(_ command: Command, payload: Data = Data()) -> Data {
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

    /// 浠庢帴鏀剁紦鍐查噷鍙栧嚭瀹屾暣甯э紱涓嶅畬鏁存椂淇濈暀鍓╀綑瀛楄妭绛夊緟涓嬩竴娆¤鍙栥€?    static func takeMessages(from buffer: inout Data) -> [Message] {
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

    /// 浠〃鎻℃墜涓婃姤鐨勫睆骞曞昂瀵革細澶х u16 瀹?+ 澶х u16 楂樸€?    static func screenSize(from message: Message) -> (width: Int, height: Int)? {
        guard message.command == Command.screenInfo.rawValue, message.payload.count >= 4 else { return nil }
        let bytes = [UInt8](message.payload.prefix(4))
        let width = Int(bytes[0]) << 8 | Int(bytes[1])
        let height = Int(bytes[2]) << 8 | Int(bytes[3])
        guard width >= 160, height >= 120, width <= 4096, height <= 4096 else { return nil }
        return (width, height)
    }

    /// 蹇冭烦璐熻浇锛氬勾銆佹湀銆佹棩銆佹椂銆佸垎銆佺銆?    static func heartbeatPayload(date: Date = Date()) -> Data {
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

    /// 鍗曚釜鍥惧儚鍖呰礋杞斤細crc16(2) + 鏈墖闀垮害(2, 澶х) + 甯у彿(4, 澶х) + 鍋忕Щ(4, 澶х) + 0xFFFFFFFF + JPEG 鍒嗙墖銆?    static func picturePayload(sequence: UInt32, offset: Int, chunk: Data, crc: UInt16) -> Data {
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
