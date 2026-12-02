import Foundation
import CoreImage
import ImageIO

/// 雅迪仪表输出：TCP 8888 发控制帧，UDP 8889 发 JPEG 分片。
/// 仪表自己拉画面，编码与发送都不能阻塞 CarPlay。
final class YadeaOutput {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    private var session: YadeaOutputSession?

    // 只在 NativeReceiver.queue 上调用。
    func start(localAddress: String, targetAddress: String) {
        stop()
        let run = YadeaOutputSession(localAddress: localAddress, targetAddress: targetAddress)
        session = run
        run.onLog = onLog
        run.onState = onState
        run.onKeyframeRequest = onKeyframeRequest
        run.start()
    }

    func append(_ data: Data, codec: VideoCodec) {
        guard codec == .h264 else { return }
        session?.append(data)
    }

    func stop() { session?.close(); session = nil }
    deinit { session?.close() }
}

final class YadeaOutputSession: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?

    private let localAddress: String
    private let targetAddress: String
    private let condition = NSCondition()
    private let decodeQueue = DispatchQueue(label: "CarWithin.yadea.decode", qos: .userInitiated)
    private let jpegQueue = DispatchQueue(label: "CarWithin.yadea.jpeg", qos: .userInitiated)
    private let receiveQueue = DispatchQueue(label: "CarWithin.yadea.control", qos: .userInitiated)
    private var control: TailingSocket?
    private var video: NinebotUDPSocket?
    private var closed = false
    private var failed = false

    private var pending = 0
    private var skipping = false
    private var encoding = false
    private var latestJPEG: Data?
    private var latestSequence: UInt64 = 0
    private var sentSequence: UInt64 = 0
    private var frameNumber: UInt32 = 0
    private var lastEncode: TimeInterval = 0
    private var waitingForKeyframe = true
    private var decoder: TailingH264Decoder?
    private var parameters = VideoParameterSets(codec: .h264)
    private var decoderNeedsRecovery = false
    private var lastDecoderErrorAt: TimeInterval = -.infinity
    private var lastDecoderRecoveryAt: TimeInterval = -.infinity
    private var canvas = (width: 800, height: 480)
    private var loggedInbound = 0

    // 后台锁屏也要转码，用 CPU 渲染避免 GPU 上下文不可用。
    private let context = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(localAddress: String, targetAddress: String) {
        self.localAddress = localAddress
        self.targetAddress = targetAddress
    }

    var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }
    private var isActive: Bool { condition.lock(); defer { condition.unlock() }; return !closed && !failed }

    func start() {
        onState?(CWL("正在连接雅迪仪表…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let socket = try TailingSocket.create()
                control = socket
                try socket.connect(localIP: localAddress, remoteIP: targetAddress, port: YadeaProtocol.controlPort)
                guard !isClosed else { return }
                onLog?(CWL("雅迪控制通道已连接 {1}:{2}", [targetAddress, String(YadeaProtocol.controlPort)]))
                try socket.write(YadeaProtocol.frame(.hello))
                onState?(CWL("仪表已连接，等待画面信息。"))
                receive(on: socket)
                openVideo()
                guard !isClosed else { return }
                runSendLoop(on: socket)
            } catch {
                guard !isClosed else { return }
                let message = CWL("雅迪连接失败：{1}", [String(describing: error.localizedDescription)])
                onLog?(message)
                onState?(message)
                condition.lock(); failed = true; condition.unlock()
                close()
            }
        }
    }

    private func openVideo() {
        do {
            let socket = try NinebotUDPSocket(localIP: localAddress, localPort: 0,
                                              remoteIP: targetAddress, remotePort: YadeaProtocol.videoPort)
            video = socket
            onLog?(CWL("雅迪图像通道已建立 UDP {1}:{2}", [targetAddress, String(YadeaProtocol.videoPort)]))
        } catch {
            onLog?(CWL("雅迪图像通道失败：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    /// 控制通道只读：仪表会回 screenInfo / status / heartbeat 等帧。
    private func receive(on socket: TailingSocket) {
        receiveQueue.async { [self] in
            var buffer = Data()
            while !isClosed {
                do {
                    let byte = try socket.readExactly(1, timeout: 30)
                    buffer.append(byte)
                    if buffer.count > 65_536 { buffer.removeFirst(buffer.count - 65_536) }
                    for message in YadeaProtocol.takeMessages(from: &buffer) {
                        handle(message)
                    }
                } catch {
                    guard !isClosed else { return }
                    onLog?(CWL("雅迪控制通道断开：{1}", [String(describing: error.localizedDescription)]))
                    condition.lock(); failed = true; condition.unlock()
                    return
                }
            }
        }
    }

    private func handle(_ message: YadeaProtocol.Message) {
        if loggedInbound < 12 {
            loggedInbound += 1
            onLog?(CWL("雅迪仪表消息 0x{1}，{2} 字节：{3}",
                [String(format: "%02x", Int(message.command)), String(message.payload.count),
                 YadeaProtocol.hex(message.payload)]))
        }
        if let size = YadeaProtocol.screenSize(from: message), size != canvas {
            canvas = size
            onLog?(CWL("雅迪仪表上报屏幕 {1}×{2}", [String(size.width), String(size.height)]))
            onState?(CWL("雅迪仪表报告 {1}×{2}", [String(size.width), String(size.height)]))
        }
    }

    private func runSendLoop(on socket: TailingSocket) {
        var nextHeartbeat = Date()
        while !isClosed {
            if Date() >= nextHeartbeat {
                try? socket.write(YadeaProtocol.frame(.heartbeat, payload: YadeaProtocol.heartbeatPayload()))
                nextHeartbeat = Date().addingTimeInterval(1)
            }
            condition.lock()
            while !closed && (latestJPEG == nil || latestSequence == sentSequence) {
                _ = condition.wait(until: Date().addingTimeInterval(0.2))
                if closed { break }
            }
            let image = latestJPEG
            let sequence = latestSequence
            let stopped = closed
            condition.unlock()
            if stopped { break }
            guard let image else { continue }
            sentSequence = sequence
            frameNumber &+= 1
            do {
                for packet in YadeaProtocol.picturePackets(sequence: frameNumber, jpeg: image) {
                    try video?.send(packet)
                }
            } catch {
                onLog?(CWL("雅迪发送失败：{1}", [String(describing: error.localizedDescription)]))
                return
            }
        }
    }

    func append(_ data: Data) {
        let keyframe = (try? AnnexB.units(in: data).contains { VideoCodec.h264.isRandomAccess($0) }) == true
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        if pending >= 8 || (skipping && !keyframe) {
            let request = !skipping
            skipping = true
            condition.unlock()
            if request { onKeyframeRequest?() }
            return
        }
        skipping = false
        pending += 1
        condition.unlock()
        decodeQueue.async { [self] in
            defer { condition.lock(); pending -= 1; condition.unlock() }
            guard isActive else { return }
            do {
                condition.lock()
                let recovery = decoderNeedsRecovery
                let mayRecover = ProcessInfo.processInfo.systemUptime - lastDecoderRecoveryAt >= 2
                if recovery && keyframe && mayRecover {
                    decoderNeedsRecovery = false
                    lastDecoderRecoveryAt = ProcessInfo.processInfo.systemUptime
                }
                condition.unlock()
                if recovery {
                    guard keyframe, mayRecover else { return }
                    decoder?.invalidate(); decoder = nil; waitingForKeyframe = true
                    onLog?(CWL("雅迪解码会话失效，正在从关键帧重建"))
                }
                let units = try AnnexB.units(in: data)
                var changed = false
                var picture: [Data] = []
                for unit in units {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { changed = true }
                    } else { picture.append(unit) }
                }
                if parameters.isComplete && (changed || decoder == nil) {
                    guard keyframe else { onKeyframeRequest?(); return }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] in self?.encode($0) },
                        failure: { [weak self] in self?.decoderFailed($0) })
                    waitingForKeyframe = true
                }
                guard let decoder, !picture.isEmpty, !waitingForKeyframe || keyframe else { return }
                waitingForKeyframe = false
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                    isKeyframe: keyframe)
                decoder.waitForFrames()
            } catch {
                waitingForKeyframe = true
                decoderFailed(error)
            }
        }
    }

    private func decoderFailed(_ error: Error) {
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        decoderNeedsRecovery = true
        let now = ProcessInfo.processInfo.systemUptime
        let report = now - lastDecoderErrorAt >= 5
        if report { lastDecoderErrorAt = now }
        condition.unlock()
        if report { onLog?(CWL("雅迪 H.264 解码失败：{1}", [String(describing: error.localizedDescription)])) }
        onKeyframeRequest?()
    }

    private func encode(_ buffer: CVPixelBuffer) {
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard !closed, !failed, !encoding, now - lastEncode >= 1.0 / 15 else { condition.unlock(); return }
        encoding = true
        lastEncode = now
        condition.unlock()
        let size = canvas
        jpegQueue.async { [self] in
            defer { condition.lock(); encoding = false; condition.unlock() }
            guard isActive else { return }
            autoreleasepool {
                let source = CIImage(cvPixelBuffer: buffer)
                let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
                let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let centered = scaled.transformed(by: CGAffineTransform(
                    translationX: (bounds.width - scaled.extent.width) / 2 - scaled.extent.minX,
                    y: (bounds.height - scaled.extent.height) / 2 - scaled.extent.minY))
                let image = centered.composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds)
                do {
                    let encoded = try TailingJPEGEncoder.encode(image, context: context, colorSpace: colorSpace)
                    condition.lock()
                    if !closed && !failed {
                        latestJPEG = encoded.data
                        latestSequence &+= 1
                        condition.broadcast()
                    }
                    condition.unlock()
                } catch {
                    onLog?(CWL("雅迪跳过无法编码的画面：{1}", [String(describing: error.localizedDescription)]))
                }
            }
        }
    }

    func close() {
        condition.lock()
        let wasClosed = closed
        closed = true
        latestJPEG = nil
        condition.broadcast()
        condition.unlock()
        if !wasClosed {
            try? control?.write(YadeaProtocol.frame(.stop))
        }
        control?.close()
        video?.close()
        decodeQueue.async { [self] in decoder?.invalidate(); decoder = nil }
    }
}
