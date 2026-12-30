import AVFoundation
import XCTest
@testable import OldMansBookClub

/// #265 — a video of an allowed length must fit the size limit, whatever was filmed. The sizes come
/// from the phone's encoder, so they're measured on real footage (see VideoCompressor) and on the
/// device (docs/SEND_DEVICE_MATRIX.md V1); these pin what's done with them, and that making a video
/// again keeps it whole.
final class VideoCompressorTests: XCTestCase {
    private var made: [URL] = []

    override func tearDown() {
        made.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func shape(_ url: URL) async throws -> (seconds: Double, displayed: CGSize) {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let size = try await track.load(.naturalSize).applying(track.load(.preferredTransform))
        return (try await asset.load(.duration).seconds, CGSize(width: abs(size.width), height: abs(size.height)))
    }

    // MARK: which result is used

    /// Runs the passes with made-up results: the size each gives in MB, or nil for one that can't be made.
    private func fit(_ limit: Int64, sizes: [Int64?], then last: VideoCompression = .unsupported) async
        -> (result: VideoCompression, ran: Int, files: [URL]) {
        var ran = 0, files: [URL] = []
        let result = await VideoCompressor.firstThatFits(limit, size: { url in
            sizes[files.firstIndex(of: url)!]!
        }, run: { pass in
            XCTAssertEqual(pass, VideoCompressor.passes[ran], "in order")
            ran += 1
            guard ran <= sizes.count, sizes[ran - 1] != nil else { return last }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pass-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: url.path, contents: Data([1]))
            files.append(url)
            return .compressed(url)
        })
        made += files
        return (result, ran, files.filter { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func used(_ result: VideoCompression) -> URL? {
        if case .compressed(let url) = result { return url }
        return nil
    }

    func testOneThatFitsIsNotMadeAgain() async {
        let (result, ran, files) = await fit(200, sizes: [200])
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(files, [used(result)])
    }

    func testOneTooLargeIsMadeAgainUntilItFits() async {
        let (result, ran, files) = await fit(200, sizes: [900, 210, 190])
        XCTAssertEqual(ran, 3)
        XCTAssertEqual(files, [used(result)], "the ones too large are cleaned up")
    }

    func testWhenNothingFitsTheSmallestIsLeftToBeRefused() async {
        let (result, ran, files) = await fit(200, sizes: [900, 800, 700, 600])
        XCTAssertEqual(ran, VideoCompressor.passes.count)
        XCTAssertEqual(files, [used(result)])
    }

    func testOneThatCannotBeMadeAgainIsLeftToBeRefusedToo() async {
        // Not .unsupported: that would send the original, which is larger still.
        let (result, _, files) = await fit(200, sizes: [900, nil])
        XCTAssertNotNil(used(result))
        XCTAssertEqual(files, [used(result)])
    }

    func testLeavingTheAppPartWayStartsAgainFromTheOriginal() async {
        let (result, _, files) = await fit(200, sizes: [900, nil], then: .interrupted)
        guard case .interrupted = result else { return XCTFail("\(result)") }
        XCTAssertEqual(files, [], "nothing left behind")
    }

    // MARK: a real video, made again at every size

    func testAPortraitVideoMadeAgainKeepsItsLengthAndStaysUpright() async throws {
        let source = try await footage(seconds: 2, portrait: true)
        let before = try await shape(source).displayed
        XCTAssertGreaterThan(before.height, before.width, "the source isn't portrait")

        // Nothing fits in one byte, so this is the last pass's result.
        let result = await VideoCompressor.compress(source, maxBytes: 1)
        let out = try XCTUnwrap(used(result), "\(result)")
        made.append(out)

        let after = try await shape(out)
        XCTAssertGreaterThan(after.displayed.height, after.displayed.width, "\(before) became \(after.displayed)")
        XCTAssertEqual(after.seconds, 2, accuracy: 0.2, "it was cut short")
    }

    /// Every frame different, so there's little for the encoder to save.
    private func footage(seconds: Int, portrait: Bool = false, width: Int = 640, height: Int = 360, fps: Int32 = 10) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("footage-\(UUID().uuidString).mov")
        made.append(url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 20_000_000]])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }   // how a phone marks it
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let block = 40
        for n in 0..<(seconds * Int(fps)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(frames.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let row = CVPixelBufferGetBytesPerRow(pixels)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
            for by in 0..<(height / block) {
                for bx in 0..<(width / block) {
                    let colour = UInt32.random(in: 0...0xFFFFFF) | 0xFF00_0000
                    for y in 0..<block { for x in 0..<block { base[(by * block + y) * row / 4 + bx * block + x] = colour } }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            frames.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }
}
