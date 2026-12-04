// Independent compositor probe. Only capture the new benchmark window, never
// save its image, and count only complete samples whose visible pixels changed.
import Foundation
import ScreenCaptureKit

final class Probe: NSObject, SCStreamOutput {
    var previous: CVPixelBuffer?
    var timebase = mach_timebase_info_data_t()

    override init() {
        super.init()
        mach_timebase_info(&timebase)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard let meta = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let status = meta[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let tick = meta[.displayTime] as? UInt64,
              let image = sample.imageBuffer else { return }
        defer { previous = image }
        if let old = previous {
            CVPixelBufferLockBaseAddress(old, .readOnly)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
                CVPixelBufferUnlockBaseAddress(old, .readOnly)
            }
            let oldStride = CVPixelBufferGetBytesPerRow(old), stride = CVPixelBufferGetBytesPerRow(image)
            let n = CVPixelBufferGetWidth(image) * 4
            if let a = CVPixelBufferGetBaseAddress(old), let b = CVPixelBufferGetBaseAddress(image),
               (0..<CVPixelBufferGetHeight(image)).allSatisfy({
                   memcmp(a + $0 * oldStride, b + $0 * stride, n) == 0
               }) { return }
        }
        print(Double(tick) * Double(timebase.numer) / Double(timebase.denom) / 1e9)
        fflush(stdout)
    }
}

@main struct Main {
    static func main() async throws {
        let pid = Int32(CommandLine.arguments[1])!
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.filter({ $0.owningApplication?.processID == pid })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let display = content.displays.first(where: { $0.frame.intersects(window.frame) }) else {
            throw NSError(domain: "No visible benchmark window", code: 1)
        }
        let filter = SCContentFilter(display: display, including: [window])
        let config = SCStreamConfiguration()
        config.sourceRect = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        let probe = Probe(), stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(probe, type: .screen, sampleHandlerQueue: DispatchQueue(label: "probe"))
        try await stream.startCapture()
        print("ready \(CGDisplayCopyDisplayMode(display.displayID)?.refreshRate ?? 0)")
        fflush(stdout)
        try await Task.sleep(nanoseconds: 60_000_000_000)
        try await stream.stopCapture()
    }
}
