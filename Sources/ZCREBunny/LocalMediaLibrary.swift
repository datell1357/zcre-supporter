import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct LocalMediaItem: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case image, video, audio
        var symbol: String {
            switch self {
            case .image: "photo"
            case .video: "film"
            case .audio: "waveform"
            }
        }
    }

    let id: UUID
    let name: String
    let kind: Kind
    let isResult: Bool
}

struct LocalMediaProject: Codable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var items: [LocalMediaItem] = []
}

enum LocalMediaOperation: Sendable {
    case trim(start: Double, end: Double)
    case extractAudio
    case resize(width: Int, height: Int)

    var outputExtension: String {
        switch self {
        case .trim: "mp4"
        case .extractAudio: "m4a"
        case .resize: "png"
        }
    }

    func run(source: URL, destination: URL) async throws {
        if case let .resize(width, height) = self {
            try Self.resize(source, destination, width: width, height: height)
            return
        }
        let asset = AVURLAsset(url: source)
        let preset: String
        let fileType: AVFileType
        let range: CMTimeRange?
        switch self {
        case let .trim(start, end):
            let duration = try await asset.load(.duration)
            guard start.isFinite, end.isFinite, start >= 0, end > start,
                  end <= duration.seconds,
                  !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
                throw LocalMediaError.invalidRange
            }
            preset = AVAssetExportPresetHighestQuality
            fileType = .mp4
            range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60_000),
                                end: CMTime(seconds: end, preferredTimescale: 60_000))
        case .extractAudio:
            guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else {
                throw LocalMediaError.noAudio
            }
            preset = AVAssetExportPresetAppleM4A
            fileType = .m4a
            range = nil
        case .resize:
            throw LocalMediaError.unsupported
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset),
              session.supportedFileTypes.contains(fileType) else { throw LocalMediaError.unsupported }
        if let range { session.timeRange = range }
        if #available(macOS 15, *) {
            try await session.export(to: destination, as: fileType)
        } else {
            session.outputURL = destination
            session.outputFileType = fileType
            await session.export()
            guard session.status == .completed else { throw session.error ?? LocalMediaError.exportFailed }
        }
    }

    /// 회전 정보를 적용하고, 지정한 PNG 크기 안에 원본 비율로 맞춘다.
    private static func resize(_ sourceURL: URL, _ destination: URL, width: Int, height: Int) throws {
        guard (1...8192).contains(width), (1...8192).contains(height) else { throw LocalMediaError.invalidSize }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw LocalMediaError.unsupported }
        let scale = min(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let w = Double(image.width) * scale, h = Double(image.height) * scale
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2, width: w, height: h))
        guard let rendered = context.makeImage(),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw LocalMediaError.exportFailed }
        CGImageDestinationAddImage(output, rendered, nil)
        guard CGImageDestinationFinalize(output) else { throw LocalMediaError.exportFailed }
    }
}

enum LocalMediaError: LocalizedError {
    case unsupported, invalidRange, invalidSize, noAudio, exportFailed

    var errorDescription: String? {
        switch self {
        case .unsupported: "지원하지 않는 미디어 형식입니다."
        case .invalidRange: "영상 길이 안에서 시작과 끝을 설정하세요."
        case .invalidSize: "가로·세로는 각각 1~8192px로 입력하세요."
        case .noAudio: "이 영상에는 오디오 트랙이 없습니다."
        case .exportFailed: "파일을 내보내지 못했습니다."
        }
    }
}

actor LocalMediaLibrary {
    nonisolated let root: URL
    private var index: URL { root.appendingPathComponent("projects.json") }

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("ZCRE Supporter/Local Media", isDirectory: true)) {
        self.root = root
    }

    nonisolated func url(for item: LocalMediaItem) -> URL {
        root.appendingPathComponent(item.id.uuidString, isDirectory: true).appendingPathComponent(item.name)
    }

    func load() throws -> [LocalMediaProject] {
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode([LocalMediaProject].self, from: Data(contentsOf: index))
    }

    func save(_ projects: [LocalMediaProject]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(projects).write(to: index, options: .atomic)
    }

    func importFile(_ source: URL) throws -> LocalMediaItem {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              let kind = Self.kind(for: source.pathExtension) else { throw LocalMediaError.unsupported }
        let item = LocalMediaItem(id: UUID(), name: source.lastPathComponent, kind: kind, isResult: false)
        return try withDestination(for: item) { try FileManager.default.copyItem(at: source, to: $0) }
    }

    private static func kind(for extensionName: String) -> LocalMediaItem.Kind? {
        switch extensionName.lowercased() {
        case "png", "jpg", "jpeg", "heic", "heif", "gif", "tiff", "tif", "webp", "bmp": return .image
        case "mp4", "mov", "m4v": return .video
        case "m4a", "mp3", "wav", "aif", "aiff", "aac", "caf", "flac": return .audio
        default: break
        }
        guard let type = UTType(filenameExtension: extensionName) else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .audio) { return .audio }
        return nil
    }

    func export(_ operation: LocalMediaOperation, from source: LocalMediaItem) async throws -> LocalMediaItem {
        let ext = operation.outputExtension
        let name = url(for: source).deletingPathExtension().lastPathComponent + " - 편집." + ext
        let kind: LocalMediaItem.Kind = switch operation {
        case .trim: .video
        case .extractAudio: .audio
        case .resize: .image
        }
        let item = LocalMediaItem(id: UUID(), name: name, kind: kind, isResult: true)
        let output = url(for: item)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try await operation.run(source: url(for: source), destination: output) }
        catch { discard(item); throw error }
        return item
    }

    func discard(_ item: LocalMediaItem) {
        try? FileManager.default.removeItem(at: url(for: item).deletingLastPathComponent())
    }

    func saveCopy(_ item: LocalMediaItem, to destination: URL) throws {
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let source = url(for: item)
        if FileManager.default.fileExists(atPath: destination.path) {
            let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                      appropriateFor: destination, create: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            let copy = staging.appendingPathComponent(item.name)
            try FileManager.default.copyItem(at: source, to: copy)
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: copy)
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private func withDestination(for item: LocalMediaItem, _ perform: (URL) throws -> Void) throws -> LocalMediaItem {
        let output = url(for: item)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try perform(output) }
        catch { discard(item); throw error }
        return item
    }
}
