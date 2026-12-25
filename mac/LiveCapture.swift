// Screen and system audio as H.264 and AAC on one steady media timeline for the LG.
// stdout packets: u32 length, u8 type, u32 time, u32 duration, data.
//   type 5: a small changed area as JPEG, drawn ahead of the video (1/60 s when the video has it, x << 16 | y).
//   type 3: pointer position (x, y in 1920x1080, x 65535 when elsewhere). 4: pointer PNG (hotspot x, y).
//   type 0: avcC, a new timeline starts. 1: video (times in 1/60 s). 2: AAC (times in 1/48000 s).
// stdin lines: "start", "play <LG currentTime>", "lead <seconds buffered on the LG>", "drawn" per area.
import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit
import VideoToolbox

let env = ProcessInfo.processInfo.environment
let maxRate = Double(env["RATE"] ?? "") ?? 0.0001
// Below about 0.9 s the LG shows only every second frame. Films get the long buffer. While
// the pointer is in use on the LG, a short one keeps the desktop responsive.
let smoothBuffer = Double(env["LEAD"] ?? "") ?? 1.0
let quickBuffer = Double(env["QUICK"] ?? "") ?? 0.45
let megabits = Double(env["MBPS"] ?? "") ?? 20
// The LG will not start until it holds over two seconds, so a new timeline opens with filler.
let filler = 3.0, fps = 60.0, audioRate = 48000.0, priming = 2112.0

func hostNow() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

// The pointer skips the video buffer. The LG draws it over the picture at once.
final class Pointer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pointer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private(set) var onScreen = false
    private var last = (-1, -1), image = Data(), ticks = 0
    func resend() { queue.async { self.last = (-1, -1); self.image = Data(); self.ticks = 0 } }
    func run(_ display: CGDirectDisplayID, _ send: @escaping (UInt8, Int, Int, Data) -> Void) {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(12), leeway: .milliseconds(1))
        t.setEventHandler { [self] in
            guard let at = CGEvent(source: nil)?.location else { return }
            let b = CGDisplayBounds(display), scale = min(1920 / b.width, 1080 / b.height)
            var now = (65535, 0)
            if b.contains(at) {
                now = (Int((at.x - b.minX) * scale + (1920 - b.width * scale) / 2), Int((at.y - b.minY) * scale + (1080 - b.height * scale) / 2))
            }
            onScreen = now.0 < 65535
            if now != last { last = now; send(3, now.0, now.1, Data()) }
            ticks += 1
            if ticks % 8 == 1 { autoreleasepool { shape(scale, send) } }
        }
        t.resume()
        timer = t
    }
    private func shape(_ scale: Double, _ send: (UInt8, Int, Int, Data) -> Void) {
        guard let c = NSCursor.currentSystem, c.image.size.width > 0 else { return }
        let w = max(1, Int(c.image.size.width * scale)), h = max(1, Int(c.image.size.height * scale))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        c.image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]), png != image else { return }
        image = png
        send(4, Int(c.hotSpot.x * scale), Int(c.hotSpot.y * scale), png)
    }
}
let pointer = Pointer()

// Large areas go at half size first, which the LG draws sooner, then once more in full detail.
let largeScale = 0.5
// Finds what changed between two frames and sends small areas ahead of the video.
final class Patches: @unchecked Sendable {
    private let queue = DispatchQueue(label: "patches", qos: .userInteractive)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var waiting = [Double](), base: CVPixelBuffer?
    private var sharpen = [() -> Void]()
    private var streakStart = 0.0, streakLast = 0.0
    private(set) var count = 0, total = 0.0
    private let tw = 48, th = 40, cols = 40, rows = 27

    func reset() { lock.withLock { waiting = []; base = nil; sharpen = [] } }
    func drawn() {
        let next: (() -> Void)? = lock.withLock {
            if !waiting.isEmpty { count += 1; total += hostNow() - waiting.removeFirst() }
            guard waiting.isEmpty else { return nil }
            return sharpen.isEmpty ? nil : sharpen.removeFirst()
        }
        next?()
    }
    func stats() -> String { lock.withLock { defer { count = 0; total = 0 }; return count == 0 ? "" : String(format: ", %d areas in %.0f ms", count, total / Double(count) * 1000) } }

    // `base` is what the LG was last given, so changes made while it is busy are not lost.
    func offer(_ new: CVPixelBuffer, slot: Int, active: Bool, _ send: @escaping (UInt8, Int, Int, Data) -> Void) {
        let old: CVPixelBuffer? = lock.withLock {
            if let first = waiting.first, hostNow() - first > 1 { waiting = [] }
            guard active, waiting.count < 3 else { if !active { base = new }; return nil }
            defer { base = new }
            return base
        }
        guard let old, old !== new else { return }
        let boxes = changes(old, new)
        // A full screen takes the LG about 100 ms to draw, so large areas go this way only just
        // after a click or key, or at the start of a change. Long ones (video, scrolling) do not.
        let started = hostNow(), area = boxes.reduce(0) { $0 + $1.width * $1.height }
        guard !boxes.isEmpty else { return }
        if area > 0.22 * 1920 * 1080 {
            if started - streakLast > 0.3 { streakStart = started }
            streakLast = started
            let acted = [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown].map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min()!
            guard acted < 1 || started - streakStart < 0.6 else { return }
            guard lock.withLock({ waiting.isEmpty }) else { lock.withLock { base = old }; return }
        }
        let large = area > 0.22 * 1920 * 1080
        lock.withLock {
            // Anything newer replaces the sharper copy of an older change.
            // One small piece at a time: a full sharp screen blocks the LG for 170 ms, which
            // starves its video and leaves it permanently behind.
            sharpen = !large ? [] : boxes.flatMap(pieces).map { piece in
                { [self] in
                    lock.withLock { waiting.append(hostNow()) }
                    give(new, [piece], slot, 1, send)
                }
            }
        }
        lock.withLock { for _ in boxes { waiting.append(started) } }
        give(new, boxes, slot, large ? largeScale : 1, send)
    }

    private func pieces(_ b: CGRect) -> [CGRect] {
        var out = [CGRect]()
        for y in stride(from: b.minY, to: b.maxY, by: 240) {
            for x in stride(from: b.minX, to: b.maxX, by: 480) { out.append(CGRect(x: x, y: y, width: min(480, b.maxX - x), height: min(240, b.maxY - y))) }
        }
        return out
    }

    private func give(_ new: CVPixelBuffer, _ boxes: [CGRect], _ slot: Int, _ shrink: Double, _ send: @escaping (UInt8, Int, Int, Data) -> Void) {
        queue.async { [self] in
            let image = CIImage(cvPixelBuffer: new)
            for b in boxes {
                var part = image.cropped(to: CGRect(x: b.minX, y: 1080 - b.maxY, width: b.width, height: b.height))
                if shrink < 1 { part = part.transformed(by: CGAffineTransform(scaleX: shrink, y: shrink)) }
                let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                guard let jpeg = context.jpegRepresentation(of: part, colorSpace: CGColorSpace(name: CGColorSpace.itur_709)!, options: [key: 0.92]) else { drawn(); continue }
                var size = Data()
                for v in [UInt16(b.width), UInt16(b.height)] { withUnsafeBytes(of: v.bigEndian) { size.append(contentsOf: $0) } }
                send(5, slot, Int(b.minX) << 16 | Int(b.minY), size + jpeg)
            }
        }
    }

    private func changes(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> [CGRect] {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0), let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return [] }
        let ra = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var dirty = [Bool](repeating: false, count: cols * rows)
        for y in 0..<1080 {
            let row = y / th * cols
            for c in 0..<cols where !dirty[row + c] {
                if memcmp(pa + y * ra + c * tw, pb + y * rb + c * tw, tw) != 0 { dirty[row + c] = true }
            }
        }
        // Join touching tiles into boxes.
        var boxes = [CGRect]()
        for i in dirty.indices where dirty[i] {
            var stack = [i], x0 = cols, x1 = 0, y0 = rows, y1 = 0
            dirty[i] = false
            while let t = stack.popLast() {
                let x = t % cols, y = t / cols
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                for ny in max(0, y - 1)...min(rows - 1, y + 1) {
                    for nx in max(0, x - 1)...min(cols - 1, x + 1) where dirty[ny * cols + nx] { dirty[ny * cols + nx] = false; stack.append(ny * cols + nx) }
                }
            }
            boxes.append(CGRect(x: x0 * tw, y: y0 * th, width: (x1 - x0 + 1) * tw, height: (y1 - y0 + 1) * th))
        }
        return boxes.count <= 4 ? boxes : [boxes.reduce(boxes[0]) { $0.union($1) }]
    }
}
let patches = Patches()

final class Live: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let work = DispatchQueue(label: "live", qos: .userInteractive)
    private let writeLock = NSLock()
    private var session: VTCompressionSession?
    private var needConfig = false
    private var latest: CVPixelBuffer?
    private var held: CVPixelBuffer?  // on the timeline from `slot`, not sent until its length is known
    private var waitingToStart = false
    private var timer: DispatchSourceTimer?
    // media time = mediaEpoch + (host - hostEpoch) * rate
    private var live = false, hostEpoch = 0.0, mediaEpoch = 0.0, rate = 1.0
    private var slot = 0, settleUntil = 0.0, aligned = false, smoothLead: Double?
    private var written = 0.0, phase = 0.0
    private var history = [[Float]](repeating: [0, 0, 0], count: 2)
    private var pending = [[Float]](repeating: [], count: 2)
    private var aacIndex = 0, audioSynced = false
    private var aac: AVAudioConverter!
    private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var targetLead = smoothBuffer, busySince: Double?, lastInput = 0.0, recent = [Double]()
    private var frames = 0, distinct = 0, bytes = 0, jumps = 0, ticks = 0, statsAt = 0.0

    func send(_ type: UInt8, _ time: Int, _ duration: Int, _ data: Data) {
        var out = Data(capacity: data.count + 13)
        for v in [UInt32(data.count + 9)] { withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) } }
        out.append(type)
        for v in [UInt32(time), UInt32(duration)] { withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) } }
        out.append(data)
        writeLock.lock(); defer { writeLock.unlock() }
        FileHandle.standardOutput.write(out)
    }

    func begin() {
        work.async { [self] in
            live = false
            guard latest != nil else { waitingToStart = true; return }
            waitingToStart = false
            if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(session) }
            session = makeSession()
            held = latest
            needConfig = true
            slot = 0; aacIndex = 0; audioSynced = false; written = 0; phase = 0; smoothLead = nil; rate = 1; aligned = false; targetLead = smoothBuffer; recent = []
            pending = [[], []]; history = [[0, 0, 0], [0, 0, 0]]
            let format = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])!
            aac = AVAudioConverter(from: pcm, to: format)!
            aac.bitRate = 192000
            // Quiet sound otherwise shrinks to tiny packets, which upset the LG's playback clock.
            aac.bitRateStrategy = AVAudioBitRateStrategy_Constant
            // Fewer, longer frames never start on this LG. It wants the normal frame rate.
            for _ in 0..<Int(filler * fps) { encode(duration: 1) }
            VTCompressionSessionCompleteFrames(session!, untilPresentationTimeStamp: .invalid)
            silence(Int(filler * audioRate))
        }
    }

    func play(_ current: Double) {
        work.async { [self] in
            guard !live, session != nil else { return }
            hostEpoch = hostNow(); mediaEpoch = current + targetLead + 0.12  // typical startup shortfall
            settleUntil = hostEpoch + filler + 1
            statsAt = hostEpoch
            live = true
        }
    }

    // Hold the LG's buffer at the target. Its clock and the Mac's drift apart over a film.
    func lead(_ value: Double) {
        work.async { [self] in
            let now = hostNow()
            guard live, now > settleUntil else { return }
            let s = smoothLead.map { $0 * 0.8 + value * 0.2 } ?? value
            smoothLead = s
            let error = targetLead - s
            let media = mediaTime(now)
            if abs(error) > (aligned ? 0.3 : 0.15) {
                aligned = true
                hostEpoch = now; mediaEpoch = media + error; rate = 1
                smoothLead = nil; settleUntil = now + 3 + abs(error); jumps += 1
                fputs("lead \(String(format: "%.2f", s)) corrected\n", stderr)
            } else {
                aligned = true
                hostEpoch = now; mediaEpoch = media
                rate = 1 + max(-maxRate, min(maxRate, error * 0.03))
            }
        }
    }

    // Move the buffer at once: repeat a moment to grow it, skip a moment to shrink it.
    func setBuffer(_ seconds: Double) {
        guard live, seconds != targetLead else { return }
        let now = hostNow()
        mediaEpoch = mediaTime(now) + seconds - targetLead
        hostEpoch = now; rate = 1
        settleUntil = now + 2; smoothLead = nil
        targetLead = seconds
        fputs(seconds == quickBuffer ? "Quick mode\n" : "Smooth mode\n", stderr)
    }

    // The app's Response setting: auto, quick or smooth.
    var feel = env["FEEL"] ?? "auto"
    func setFeel(_ f: String) { work.async { self.feel = f } }

    private func chooseBuffer(_ now: Double) {
        guard now > settleUntil else { return }
        if feel == "quick" { return setBuffer(quickBuffer) }
        if feel == "smooth" { return setBuffer(smoothBuffer) }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .scrollWheel, .keyDown]
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min()!
        if pointer.onScreen, idle < 0.3 {
            lastInput = now
            // A knock of the mouse should not disturb a film.
            if busySince == nil { busySince = now }
            let video = recent.filter { $0 > now - 2 }.count >= 30
            if !video || now - busySince! > 0.35 { setBuffer(quickBuffer) }
        } else {
            busySince = nil
            recent.removeAll { $0 < now - 2 }
            if now - lastInput > 6, recent.count >= 30 { setBuffer(smoothBuffer) }
        }
    }

    private func mediaTime(_ host: Double) -> Double { mediaEpoch + (host - hostEpoch) * rate }

    private func makeSession() -> VTCompressionSession {
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: 1920, height: 1080, codecType: kCMVideoCodecType_H264, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard let s else { fputs("No hardware encoder \(status)\n", stderr); exit(4) }
        let options: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, true),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_4_2),
            (kVTCompressionPropertyKey_AllowFrameReordering, false),
            (kVTCompressionPropertyKey_ExpectedFrameRate, 60),
            (kVTCompressionPropertyKey_AverageBitRate, megabits * 1e6),
            (kVTCompressionPropertyKey_DataRateLimits, [megabits * 1.4e6 / 8, 1.0]),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 5),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 300),
        ]
        for (key, value) in options {
            let e = VTSessionSetProperty(s, key: key, value: value as CFTypeRef)
            if e != noErr { fputs("Encoder option \(key) \(e)\n", stderr) }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    private func encode(duration: Int) {
        guard let session, let held else { return }
        let time = slot
        slot += duration
        frames += 1
        VTCompressionSessionEncodeFrame(session, imageBuffer: held, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: 60), duration: CMTime(value: CMTimeValue(duration), timescale: 60), frameProperties: nil, infoFlagsOut: nil) { [self] status, _, sample in
            guard status == noErr, let sample, let block = sample.dataBuffer else { fputs("Encode \(status)\n", stderr); return }
            if needConfig, let atoms = sample.formatDescription?.extensions[.sampleDescriptionExtensionAtoms]?.propertyListRepresentation as? [String: Any], let avcC = atoms["avcC"] as? Data {
                needConfig = false
                send(0, 0, 0, avcC)
            }
            guard let data = try? block.dataBytes() else { return }
            bytes += data.count
            send(1, time, duration, data)
        }
    }

    private func tick() {
        guard live else { return }
        let now = hostNow(), media = mediaTime(now)
        // Always 60 even frames a second, repeats included. The LG locks on to the rate it
        // starts with and drops frames when it changes, for example to 24 during a film.
        while Int(media * fps) > slot {
            if latest !== held { distinct += 1; recent.append(now) }
            held = latest
            encode(duration: 1)
        }
        ticks += 1
        if ticks % 50 == 0 { chooseBuffer(now) }
        let behind = (media - 0.3) * audioRate - written
        if behind > 0 { silence(Int(behind) + 4800) }
        if now - statsAt >= 3 {
            let t = now - statsAt
            fputs(String(format: "Mac sent %.0f/s, new images %.0f/s, %.1f Mbps, lead %.2f, clock %+.0f ppm, corrections %d", Double(frames) / t, Double(distinct) / t, Double(bytes) * 8e-6 / t, smoothLead ?? 0, (rate - 1) * 1e6, jumps) + patches.stats() + "\n", stderr)
            frames = 0; distinct = 0; bytes = 0; statsAt = now
        }
    }

    private func silence(_ n: Int) {
        let zeros = [Float](repeating: 0, count: n)
        push([zeros, zeros])
    }

    private func push(_ channels: [[Float]]) {
        written += Double(channels[0].count)
        for c in 0..<2 { pending[c] += channels[c] }
        while pending[0].count >= 1024 {
            let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1024)!
            input.frameLength = 1024
            for c in 0..<2 {
                pending[c].withUnsafeBufferPointer { input.floatChannelData![c].update(from: $0.baseAddress!, count: 1024) }
                pending[c].removeFirst(1024)
            }
            var given = false
            while true {
                let output = AVAudioCompressedBuffer(format: aac.outputFormat, packetCapacity: 1, maximumPacketSize: aac.maximumOutputPacketSize)
                var error: NSError?
                let status = aac.convert(to: output, error: &error) { _, state in
                    if given { state.pointee = .noDataNow; return nil }
                    given = true; state.pointee = .haveData; return input
                }
                if let error { fputs("AAC \(error)\n", stderr) }
                guard output.packetCount > 0 else { break }
                send(2, aacIndex * 1024, 1024, Data(bytes: output.data, count: Int(output.byteLength)))
                aacIndex += 1
                if status != .haveData { break }
            }
        }
    }

    private func audio(_ sample: CMSampleBuffer) {
        guard live else { return }
        var input = [[Float]]()
        try? sample.withAudioBufferList { list, _ in
            guard list.count == 2 else { return }
            for b in list { input.append(Array(UnsafeBufferPointer(start: b.mData!.assumingMemoryBound(to: Float.self), count: sample.numSamples))) }
        }
        guard input.count == 2, !input[0].isEmpty else { return }
        // The encoder delays its output by the priming samples, so feed it that much early.
        let wanted = mediaTime(sample.presentationTimeStamp.seconds) * audioRate - priming
        var error = wanted - written
        // Line up exactly at the start, then follow with inaudible speed changes.
        let slack = audioSynced ? 4800.0 : 500.0
        if error < -slack { return }
        if error > slack { silence(Int(error)); error = 0 }
        audioSynced = true
        let step = 1 / (rate * (1 + max(-0.002, min(0.002, error / audioRate))))
        let n = input[0].count
        var out = [[Float]](repeating: [], count: 2), end = phase
        for c in 0..<2 {
            let x = history[c] + input[c]
            var p = phase
            out[c].reserveCapacity(n + 8)
            while p < Double(n) {
                let i = Int(p), f = Float(p - Double(i))
                let a = x[i], b = x[i + 1], d = x[i + 2], e = x[i + 3]
                let c1 = 0.5 * (d - a), c2 = a - 2.5 * b + 2 * d - 0.5 * e, c3 = 0.5 * (e - a) + 1.5 * (b - d)
                out[c].append(((c3 * f + c2) * f + c1) * f + b)
                p += step
            }
            end = p - Double(n)
            history[c] = Array(x.suffix(3))
        }
        phase = end
        push(out)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { fputs("\(error)\n", stderr); exit(1) }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { audio(sample); return }
        guard let image = sample.imageBuffer else { return }
        latest = image
        patches.offer(image, slot: slot, active: live && targetLead == quickBuffer) { [self] in send($0, $1, $2, $3) }
        if waitingToStart { begin() }
    }

    func run() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: work)
        t.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(200))
        t.setEventHandler { [self] in tick() }
        t.resume()
        timer = t
        Thread { [self] in
            while let line = readLine() {
                let p = line.split(separator: " "), v = p.count > 1 ? Double(p[1]) : nil
                if p.first == "start" { begin(); pointer.resend(); patches.reset() }
                if p.first == "drawn" { patches.drawn() }
                if p.first == "feel", p.count > 1 { setFeel(String(p[1])) }
                if p.first == "play", let v { play(v) }
                if p.first == "lead", let v { lead(v) }
            }
            exit(0)
        }.start()
    }
}

// A Mac screen of exactly the LG's size. It exists while this process runs.
func makeSecondScreen() -> CGVirtualDisplay? {
    let d = CGVirtualDisplayDescriptor()
    d.queue = DispatchQueue(label: "second-screen")
    d.name = "LG (Mac Mirror)"
    d.maxPixelsWide = 1920; d.maxPixelsHigh = 1080
    // With the real 65-inch size and vendor 0x4d4d, macOS never switched the screen on.
    d.sizeInMillimeters = CGSize(width: 600, height: 340)
    d.vendorID = 0x3456; d.productID = 0x1234; d.serialNum = 1
    guard let display = CGVirtualDisplay(descriptor: d) else { return nil }
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 0
    settings.modes = [CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: 60)]
    return display.apply(settings) ? display : nil
}

@main struct Main {
    static func main() async throws {
        let second = env["SECOND_SCREEN"] == nil ? nil : makeSecondScreen()
        if env["SECOND_SCREEN"] != nil, second == nil { fputs("Second screen unavailable, mirroring instead\n", stderr) }
        let wanted = second?.displayID ?? CGMainDisplayID()
        var found: SCDisplay?
        for _ in 0..<20 where found == nil {
            found = try await SCShareableContent.current.displays.first { $0.displayID == wanted }
            if found == nil { try await Task.sleep(nanoseconds: 250_000_000) }
        }
        guard let display = found else { fputs("Screen not found\n", stderr); exit(2) }
        fputs("Capturing \(second == nil ? "main" : "second") screen, \(CGDisplayPixelsWide(wanted))x\(CGDisplayPixelsHigh(wanted)) points\n", stderr)
        let config = SCStreamConfiguration()
        config.width = 1920; config.height = 1080
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.preservesAspectRatio = true
        config.minimumFrameInterval = .zero
        config.queueDepth = 8; config.showsCursor = false
        config.capturesAudio = true; config.sampleRate = 48000; config.channelCount = 2
        let out = Live()
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: out)
        for kind in [SCStreamOutputType.screen, .audio] { try stream.addStreamOutput(out, type: kind, sampleHandlerQueue: out.work) }
        try await stream.startCapture()
        out.run()
        pointer.run(wanted) { out.send($0, $1, $2, $3) }
        while true {
            try await Task.sleep(nanoseconds: 500_000_000)
            if second == nil ? CGMainDisplayID() != wanted : CGDisplayIsOnline(wanted) == 0 { exit(3) }
            withExtendedLifetime((stream, second)) {}
        }
    }
}
