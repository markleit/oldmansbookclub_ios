import AVFoundation
import UIKit

/// What compressing a queued video came to (#204 PR 5).
enum VideoCompression {
    /// The compressed copy, in a temporary file the engine moves into the outbox.
    case compressed(URL)
    /// Can't be compressed (no preset fits, or the export failed): send the original.
    case unsupported
    /// Stopped part-way — the app was suspended. Start again from the original next time.
    case interrupted
}

/// #146 — HEVC 1080p, matching photos' "resize before upload". Moved out of the chat screen in
/// #204 PR 5: the engine compresses a video after it's queued, so the composer is free at once.
///
/// HEVC rather than H.264 for the picture it gives at the same size; AVPlayer has played it since
/// iOS 11. AVAssetExportSession doesn't upscale, so a small source stays small.
///
/// #265 — a preset fixes the resolution, not the size. Measured on real footage, this one gives about
/// 7 Mbps at 30 fps, 13 at 60 and 47 at 240 (slow motion): the 100 MB cap was reached after about two
/// minutes, one, or a few seconds, not the five the app allowed. And a video already in HEVC 1080p,
/// which is how iPhones record, is copied through as it is. So when the result is too large, it's
/// made again to fit: the whole video, at a lower quality, and at a lower resolution if need be.
enum VideoCompressor {
    struct Pass: Equatable {
        let preset: String
        /// Compress every frame again. Otherwise a source already in the preset's format is copied
        /// through, whatever size was asked for.
        let reencode: Bool
    }

    static let passes = [
        Pass(preset: AVAssetExportPresetHEVC1920x1080, reencode: false),
        Pass(preset: AVAssetExportPresetHEVC1920x1080, reencode: true),
        Pass(preset: AVAssetExportPreset1280x720, reencode: true),
        Pass(preset: AVAssetExportPreset960x540, reencode: true),
    ]

    /// `progress` gets 0–1 about once a second (it feeds the "Sending video" progress iOS shows
    /// while it keeps the work going — design v2), starting over if it has to be made again.
    /// Cancelling the calling task stops the export: iOS ended that, and it starts again from the
    /// original the next time the app runs.
    static func compress(_ source: URL, maxBytes: Int64 = SendItem.maxVideoBytes,
                         progress: @escaping (Double) -> Void = { _ in }) async -> VideoCompression {
        await firstThatFits(maxBytes, size: size) { pass in
            await run(pass, on: source, maxBytes: maxBytes, progress: progress)
        }
    }

    /// The result of the first pass that fits; if none does, the last one's, for the caller to refuse.
    /// Leaves no other file behind.
    static func firstThatFits(_ maxBytes: Int64, size: (URL) -> Int64,
                              run: (Pass) async -> VideoCompression) async -> VideoCompression {
        var tooLarge: URL?
        for pass in passes {
            let result = await run(pass)
            guard case .compressed(let output) = result else {
                // A later try that can't be made at all: what there is already is too large.
                if case .unsupported = result, let tooLarge { return .compressed(tooLarge) }
                if let tooLarge { try? FileManager.default.removeItem(at: tooLarge) }
                return result
            }
            if let tooLarge { try? FileManager.default.removeItem(at: tooLarge) }
            if size(output) <= maxBytes { return result }
            tooLarge = output
        }
        return tooLarge.map { .compressed($0) } ?? .unsupported
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
    }

    private static func run(_ pass: Pass, on source: URL, maxBytes: Int64,
                            progress: @escaping (Double) -> Void) async -> VideoCompression {
        if Task.isCancelled { return .interrupted }
        let asset = AVURLAsset(url: source)
        let preset = AVAssetExportSession.exportPresets(compatibleWith: asset).contains(pass.preset)
            ? pass.preset
            : AVAssetExportPreset1920x1080
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { return .unsupported }
        if pass.reencode {
            // Drawing each frame is what forces the re-encode. It also turns the video upright, and at
            // these sizes 30 fps looks better than more frames with fewer bits each.
            guard let composition = try? await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset) else {
                return .unsupported
            }
            composition.frameDuration = CMTimeMaximum(composition.frameDuration, CMTime(value: 1, timescale: 30))
            export.videoComposition = composition
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        export.outputURL = output
        export.outputFileType = .mp4
        // Aimed a little under: the encoder can overshoot.
        export.fileLengthLimit = maxBytes / 10 * 9
        // The index goes at the front, so a long video starts playing before it has all arrived.
        export.shouldOptimizeForNetworkUse = true
        // The completion-handler API, not iOS 18's `export(to:as:)`: the deployment target is 16.
        nonisolated(unsafe) let session = export
        let reporting = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(for: .seconds(1))
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                export.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }
        reporting.cancel()
        if export.status == .completed { return .compressed(output) }
        try? FileManager.default.removeItem(at: output)
        // An export iOS stopped because the app left the foreground is worth trying again; a
        // failure with the app in front is the asset's, so the original goes instead.
        let wasInterrupted = export.status == .cancelled
            || (export.error as? AVError)?.code == .operationInterrupted
            || (export.error as? AVError)?.code == .sessionWasInterrupted
            || UIApplication.shared.applicationState != .active
        return wasInterrupted ? .interrupted : .unsupported
    }
}
