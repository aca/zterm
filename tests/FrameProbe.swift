// Window-only key-to-frame probe for bench_mac.py, using the WindowServer clock.
import AppKit
import ScreenCaptureKit

final class FrameProbe: NSObject, SCStreamOutput {
    let (frames, sender) = AsyncStream<(Bool, UInt64)>.makeStream()

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first,
            let time = info[.displayTime] as? UInt64,
            let image = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let stride = CVPixelBufferGetBytesPerRow(image)
        let bytes = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
        // A narrow window may be letterboxed inside the capture surface.
        for y in (height * 2 / 5)..<(height * 7 / 10) {
            for x in 0..<width {
                let i = y * stride + x * 4
                let contrast = Int(bytes[i + 2]) - Int(bytes[i])
                if abs(contrast) > 150 {
                    sender.yield((contrast > 0, time))
                    return
                }
            }
        }
    }
}

@main
struct Probe {
    static func main() async throws {
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              CGDisplayIsAsleep(CGMainDisplayID()) == 0 else {
            fputs("Need an awake display and existing accessibility + screen recording access\n", stderr)
            exit(2)
        }
        let pid = pid_t(CommandLine.arguments[1])!
        let count = Int(CommandLine.arguments[2])!
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 300
        }) else {
            fputs("No visible benchmark window\n", stderr)
            exit(2)
        }
        let conf = SCStreamConfiguration()
        conf.width = 320
        conf.height = 220
        conf.pixelFormat = kCVPixelFormatType_32BGRA
        conf.minimumFrameInterval = .zero
        conf.showsCursor = false
        conf.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                              configuration: conf, delegate: nil)
        let probe = FrameProbe()
        try stream.addStreamOutput(probe, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames"))
        try await stream.startCapture()
        var clock = mach_timebase_info_data_t()
        mach_timebase_info(&clock)
        print(clock.numer, clock.denom)
        var red = false
        var sent: UInt64 = 0
        var received = 0
        for await (color, displayed) in probe.frames {
            guard color == red, displayed > sent else { continue }
            if sent != 0 {
                print(sent, displayed)
                received += 1
                if received == count { break }
            }
            // Vary the phase relative to refresh. Never broadcast to the active app.
            try await Task.sleep(nanoseconds: UInt64(25_000 + (received * 7919) % 25000) * 1000)
            let down = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true)!
            let up = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false)!
            down.flags = []
            up.flags = []
            red.toggle()
            sent = mach_absolute_time()
            down.postToPid(pid)
            up.postToPid(pid)
        }
        try await stream.stopCapture()
    }
}
