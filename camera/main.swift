import AppKit
import AVFoundation
import CoreImage

// LaunchServices runs this bundle as the camera permission holder, including for SSH callers.
let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { exit(2) }
let operation = args[0]
let directory = URL(fileURLWithPath: args[1], isDirectory: true)

@Sendable func finish(_ data: Data, _ filename: String) -> Never {
    do { try data.write(to: directory.appendingPathComponent(filename), options: .atomic) }
    catch { exit(1) }
    exit(0)
}

@Sendable func fail(_ message: String) -> Never {
    finish(Data(message.utf8), "error")
}

@Sendable func permission() -> String {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: return "authorized"
    case .notDetermined: return "not_determined"
    case .denied: return "denied"
    case .restricted: return "restricted"
    @unknown default: return "unknown"
    }
}

@Sendable func cameras() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera],
                                     mediaType: .video, position: .unspecified).devices
}

final class Frames: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let context = CIContext()
    var watchdog: DispatchSourceTimer?
    var firstFrame: CMTime?
    var motion = false
    var pendingRequest = ""
    var lastRequest = ""
    var lastActivity = ProcessInfo.processInfo.systemUptime
    // A recording request is "<token> <angle> <seconds> <scale> [zoom]": every frame for that
    // long goes to rec-<token>/<index>-<ms>.jpg, then frame.jpg answers with a JSON summary.
    var recording: (token: String, angle: String, zoom: CGFloat, start: CMTime, end: CMTime, scale: CGFloat,
                    folder: URL, count: Int)?

    func jpeg(_ buffer: CVPixelBuffer, angle: String, zoom: CGFloat, scale: CGFloat, quality: CGFloat) -> Data? {
        let orientation: CGImagePropertyOrientation = ["90": .right, "180": .down, "270": .left][angle] ?? .up
        var image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        if zoom > 1 {
            let bounds = image.extent
            let width = max(1, floor(bounds.width / zoom))
            let height = max(1, floor(bounds.height / zoom))
            image = image.cropped(to: CGRect(x: floor(bounds.midX - width / 2),
                                             y: floor(bounds.midY - height / 2), width: width, height: height))
        }
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        return context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality])
    }

    func record(_ buffer: CVPixelBuffer, at timestamp: CMTime) {
        guard var rec = recording else { return }
        let elapsed = (timestamp - rec.start).seconds
        if timestamp >= rec.end {
            recording = nil
            let summary = "{\"folder\": \"\(rec.folder.lastPathComponent)\", \"count\": \(rec.count)}"
            do {
                try (Data(rec.token.utf8) + Data(summary.utf8)).write(
                    to: directory.appendingPathComponent("frame.jpg"), options: .atomic)
            } catch { fail(error.localizedDescription) }
            return
        }
        guard let data = jpeg(buffer, angle: rec.angle, zoom: rec.zoom, scale: rec.scale, quality: 0.8) else {
            fail("Could not encode camera frame.")
        }
        let name = String(format: "%05d-%06d.jpg", rec.count, Int((elapsed * 1000).rounded()))
        do { try data.write(to: rec.folder.appendingPathComponent(name)) } catch { fail(error.localizedDescription) }
        rec.count += 1
        recording = rec
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        watchdog?.schedule(deadline: .now() + 12)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        if firstFrame == nil { firstFrame = timestamp }
        guard let firstFrame, (timestamp - firstFrame).seconds >= 0.5,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if recording != nil {
            lastActivity = now
            record(buffer, at: timestamp)
            return
        }
        let request = (try? String(contentsOf: directory.appendingPathComponent("request"),
                                   encoding: .utf8)) ?? ""
        guard !request.isEmpty, request != lastRequest else {
            if now - lastActivity >= 15 { exit(0) }
            return
        }
        var fields = request.split(separator: " ").map(String.init)
        let wantsMotion = fields.last == "motion"
        if wantsMotion != motion { exit(0) } // Client relaunches with the requested camera format.
        if wantsMotion { fields.removeLast() }
        var zoom: CGFloat = 1
        if fields.count == 3 || fields.count == 5 {
            guard let value = Double(fields.removeLast()), (1...8).contains(value) else { fail("Invalid zoom.") }
            zoom = CGFloat(value)
        }
        if fields.count == 4 {
            // Recording starts on the first sample after the request; the client sends its
            // command once "rolling" names the token, so the change is on camera from its start.
            guard let seconds = Double(fields[2]), seconds > 0, seconds <= 30,
                  let scale = Double(fields[3]), scale > 0, scale <= 1 else { fail("Malformed recording request.") }
            lastRequest = request
            lastActivity = now
            let folder = directory.appendingPathComponent("rec-" + fields[0], isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(fields[0].utf8).write(to: directory.appendingPathComponent("rolling"), options: .atomic)
            } catch { fail(error.localizedDescription) }
            recording = (fields[0], fields[1], zoom, timestamp, timestamp + CMTime(seconds: seconds, preferredTimescale: 1000),
                         CGFloat(scale), folder, 0)
            record(buffer, at: timestamp)
            return
        }
        // Use a sample delivered after the request was observed, including after a firmware step.
        if pendingRequest != request {
            pendingRequest = request
            return
        }
        lastRequest = request
        lastActivity = now
        guard fields.count == 2 else { fail("Malformed frame request.") }
        guard let still = jpeg(buffer, angle: fields[1], zoom: zoom, scale: 1, quality: 0.9)
        else { fail("Could not encode camera frame.") }
        do {
            try (Data(fields[0].utf8) + still).write(to: directory.appendingPathComponent("frame.jpg"),
                                                  options: .atomic)
        } catch { fail(error.localizedDescription) }
    }
}

func run() {
    if operation == "devices" {
        let result: [String: Any] = ["cameras": cameras().map { ["id": $0.uniqueID, "name": $0.localizedName] },
                                     "camera_permission": permission()]
        do { finish(try JSONSerialization.data(withJSONObject: result), "result.json") }
        catch { fail(error.localizedDescription) }
    }
    if operation == "capture" {
        let fd = open(directory.appendingPathComponent("worker.lock").path, O_RDWR)
        guard fd >= 0 else { fail("Cannot open camera worker lock.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
    }
    if permission() == "not_determined" {
        let done = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .video) { _ in done.signal() }
        if done.wait(timeout: .now() + 90) == .timedOut {
            fail("Camera permission timed out. Approve Agent Eyes Camera on the Mac desktop.")
        }
    }
    guard permission() == "authorized" else {
        fail("Allow Agent Eyes Camera in System Settings > Privacy & Security > Camera.")
    }
    if operation == "authorize" { finish(Data("true".utf8), "result.json") }
    guard operation == "capture" else { fail("Unknown camera operation.") }
    let devices = cameras()
    let matches = args.count == 3 ? devices.filter { $0.uniqueID == args[2] || $0.localizedName == args[2] } : devices
    guard matches.count == 1, let camera = matches.first else {
        fail("Expected one matching camera, found \(matches.count). Run devices and choose --camera ID.")
    }

    let session = AVCaptureSession()
    do {
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else { fail("Cannot open camera input.") }
        session.addInput(input)
    } catch { fail(error.localizedDescription) }
    let frames = Frames()
    let request = try? String(contentsOf: directory.appendingPathComponent("request"), encoding: .utf8)
    frames.motion = request?.hasSuffix(" motion") == true
    let output = AVCaptureVideoDataOutput()
    output.alwaysDiscardsLateVideoFrames = true
    output.setSampleBufferDelegate(frames, queue: DispatchQueue(label: "frames"))
    guard session.canAddOutput(output) else { fail("Cannot attach video output.") }
    session.addOutput(output)

    func rank(_ format: AVCaptureDevice.Format) -> (Int64, Double) {
        let size = format.formatDescription.dimensions
        let pixels = Int64(size.width) * Int64(size.height)
        return (pixels, format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
    }
    // USB cameras can report nominal 30 fps as 29.97 or 30.00003.
    func supportsMotion(_ range: AVFrameRateRange) -> Bool {
        range.minFrameRate <= 30.05 && range.maxFrameRate >= 29.95
    }
    var formats = camera.formats.filter { $0.formatDescription.mediaType == .video }
    if frames.motion {
        formats = formats.filter { format in
            let size = format.formatDescription.dimensions
            return size.width == 1920 && size.height == 1080 &&
                format.videoSupportedFrameRateRanges.contains(where: supportsMotion)
        }
        if formats.isEmpty { fail("Camera does not support 1920×1080 at 30 fps. Use --mode detail.") }
    }
    guard let format = formats.max(by: { rank($0) < rank($1) }) else { fail("Camera has no video formats.") }
    do {
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        camera.activeFormat = format
        if frames.motion, let range = format.videoSupportedFrameRateRanges.first(where: supportsMotion) {
            let duration = min(range.maxFrameDuration, max(range.minFrameDuration, CMTime(value: 1, timescale: 30)))
            camera.activeVideoMinFrameDuration = duration
            camera.activeVideoMaxFrameDuration = duration
        }
    } catch { fail(error.localizedDescription) }
    let size = format.formatDescription.dimensions
    output.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: size.width,
        kCVPixelBufferHeightKey as String: size.height
    ]
    withExtendedLifetime((session, frames)) {
        let watchdog = DispatchSource.makeTimerSource()
        watchdog.schedule(deadline: .now() + 12)
        watchdog.setEventHandler {
            fail("Camera produced no frames in 12 seconds. Check the connection and other camera users.")
        }
        frames.watchdog = watchdog
        watchdog.resume()
        session.startRunning()
        let activeSize = camera.activeFormat.formatDescription.dimensions
        guard activeSize.width == size.width, activeSize.height == size.height else {
            fail("Camera started at \(activeSize.width)×\(activeSize.height), expected \(size.width)×\(size.height).")
        }
        DispatchSemaphore(value: 0).wait()
    }
}

_ = NSApplication.shared
DispatchQueue.global().async { run() }
RunLoop.main.run()
