import AVFoundation
import Foundation
import ImageIO
import Testing
@testable import ZCREBunny

@Test @MainActor func localLibraryPersistsProjectsAndResizesARealImage() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LocalMediaLibrary(root: root)
    let source = try await library.importFile(#require(DemoMedia.image.url))
    let output = try await library.export(.resize(width: 192, height: 108), from: source)
    let project = LocalMediaProject(name: "오프라인 프로젝트", items: [source, output])
    try await library.save([project])
    let reopened = try await LocalMediaLibrary(root: root).load()
    #expect(reopened.first?.id == project.id)
    #expect(reopened.first?.items.map(\.id) == [source.id, output.id])
    let url = library.url(for: output)
    let destination = root.appendingPathComponent("copy.png")
    try await library.saveCopy(output, to: destination)
    try await library.saveCopy(output, to: destination)
    #expect(try Data(contentsOf: url) == Data(contentsOf: destination))
    let imageSource = try #require(CGImageSourceCreateWithURL(destination as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
    #expect(image.width == 192)
    #expect(image.height == 108)
}

@Test @MainActor func localVideoTrimExportsPlayableMedia() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LocalMediaLibrary(root: root)
    let source = try await library.importFile(#require(DemoMedia.video.url))
    let duration = try await AVURLAsset(url: library.url(for: source)).load(.duration).seconds
    let end = min(duration, 0.75)
    let trimmed = try await library.export(.trim(start: 0, end: end), from: source)
    let asset = AVURLAsset(url: library.url(for: trimmed))
    #expect(try await asset.load(.isPlayable))
    #expect(abs(try await asset.load(.duration).seconds - end) < 0.15)
    await #expect(throws: LocalMediaError.noAudio) { try await library.export(.extractAudio, from: source) }
    // 번들 MP4에는 오디오가 없어 별도 번들 WAV를 붙인 영상으로 추출을 검증한다.
    let inputVideo = AVURLAsset(url: library.url(for: trimmed))
    let inputAudio = AVURLAsset(url: try #require(DemoMedia.audio.url))
    let composition = AVMutableComposition()
    let range = CMTimeRange(start: .zero, duration: try await inputVideo.load(.duration))
    for (input, type) in [(inputVideo, AVMediaType.video), (inputAudio, .audio)] {
        let tracks = try await input.loadTracks(withMediaType: type)
        let track = try #require(tracks.first)
        let target = try #require(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
        let sourceRange = try await track.load(.timeRange)
        try target.insertTimeRange(CMTimeRange(start: sourceRange.start, duration: min(sourceRange.duration, range.duration)),
                                   of: track, at: .zero)
    }
    let muxedURL = root.appendingPathComponent("with-audio.mp4")
    let session = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
    if #available(macOS 15, *) { try await session.export(to: muxedURL, as: .mp4) }
    else {
        session.outputURL = muxedURL
        session.outputFileType = .mp4
        await session.export()
        #expect(session.status == .completed)
    }
    let muxed = try await library.importFile(muxedURL)
    let audio = try await library.export(.extractAudio, from: muxed)
    let audioAsset = AVURLAsset(url: library.url(for: audio))
    #expect(try await audioAsset.loadTracks(withMediaType: .audio).count == 1)
    #expect(try await audioAsset.loadTracks(withMediaType: .video).isEmpty)
}
