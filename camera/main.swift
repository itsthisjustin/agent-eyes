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
    let orientation: CGImagePropertyOrientation
    var firstFrame: CMTime?

    init(clockwiseDegrees: String) {
        orientation = ["0": .up, "90": .right, "180": .down, "270": .left][clockwiseDegrees] ?? .up
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        if firstFrame == nil { firstFrame = timestamp }
        guard let firstFrame, (timestamp - firstFrame).seconds >= 0.5,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let jpeg = CIContext().jpegRepresentation(of: image, colorSpace: colorSpace,
              options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9])
        else { fail("Could not encode camera frame.") }
        finish(jpeg, "frame.jpg")
    }
}

func run() {
    if operation == "devices" {
        let result: [String: Any] = ["cameras": cameras().map { ["id": $0.uniqueID, "name": $0.localizedName] },
                                     "camera_permission": permission()]
        do { finish(try JSONSerialization.data(withJSONObject: result), "result.json") }
        catch { fail(error.localizedDescription) }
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
    guard operation == "frame", args.count >= 3 else { fail("Unknown camera operation.") }
    let devices = cameras()
    let matches = args.count == 4 ? devices.filter { $0.uniqueID == args[3] || $0.localizedName == args[3] } : devices
    guard matches.count == 1, let camera = matches.first else {
        fail("Expected one matching camera, found \(matches.count). Run devices and choose --camera ID.")
    }

    let session = AVCaptureSession()
    do {
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else { fail("Cannot open camera input.") }
        session.addInput(input)
    } catch { fail(error.localizedDescription) }
    if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
    let frames = Frames(clockwiseDegrees: args[2])
    let output = AVCaptureVideoDataOutput()
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    output.alwaysDiscardsLateVideoFrames = true
    output.setSampleBufferDelegate(frames, queue: DispatchQueue(label: "frames"))
    guard session.canAddOutput(output) else { fail("Cannot attach video output.") }
    session.addOutput(output)
    withExtendedLifetime((session, frames)) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
            fail("Camera produced no frames in 12 seconds. Check the connection and other camera users.")
        }
        session.startRunning()
        DispatchSemaphore(value: 0).wait()
    }
}

_ = NSApplication.shared
DispatchQueue.global().async { run() }
RunLoop.main.run()
