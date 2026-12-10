import AVFoundation
import ImageIO
import SwiftUI

/// 설치된 번들에서 화면을 활성화하지 않고 두 작업실의 진입 경로를 검사한다.
@MainActor
enum LocalWorkspaceVerification {
    static func run() async -> Bool {
        async let zcut = ZCREWorkspaceController.shared.verifyZCUTInBackground()
        let local = await verifyEditor()
        let zcutPassed = await zcut
        return local && zcutPassed
    }

    private static func verifyEditor() async -> Bool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zcre-local-qa-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = LocalMediaEditor(library: LocalMediaLibrary(root: root))
        let view = NSHostingView(rootView: LocalMediaView(editor: editor))
        view.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        view.layoutSubtreeIfNeeded()
        await editor.load()
        editor.createProject("로컬 검증")
        guard await settle(editor) else { return false }
        editor.importFiles(DemoMedia.allCases.compactMap(\.url))
        guard await settle(editor),
              let video = editor.project?.items.first(where: { $0.kind == .video }),
              let image = editor.project?.items.first(where: { $0.kind == .image }) else {
            print("localEditor=FAIL stage=import")
            return false
        }
        editor.export(.trim(start: 0, end: 0.75), item: video)
        guard await settle(editor), let clip = editor.selected, clip.isResult else { return false }
        editor.export(.resize(width: 320, height: 180), item: image)
        guard await settle(editor), let png = editor.selected, png.isResult else { return false }
        let save = root.appendingPathComponent("saved.mp4")
        editor.saveCopy(clip, to: save)
        guard await settle(editor) else { return false }
        let asset = AVURLAsset(url: save)
        let duration = try? await asset.load(.duration).seconds
        let playback = (try? await asset.load(.isPlayable)) == true
        let reopened = try? await LocalMediaLibrary(root: root).load()
        let source = CGImageSourceCreateWithURL(editor.library.url(for: png) as CFURL, nil)
        let outputImage = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let passed = playback && duration.map { abs($0 - 0.75) < 0.15 } == true
            && outputImage?.width == 320 && outputImage?.height == 180
            && reopened?.first?.items.count == 5
        print("localEditor=\(passed ? "PASS" : "FAIL") videoPlayable=\(playback) duration=\(duration ?? 0) png=\(outputImage?.width ?? 0)x\(outputImage?.height ?? 0) restoredItems=\(reopened?.first?.items.count ?? 0)")
        return passed
    }

    private static func settle(_ editor: LocalMediaEditor) async -> Bool {
        for _ in 0..<200 where editor.busy { try? await Task.sleep(for: .milliseconds(100)) }
        if editor.busy || editor.error != nil {
            print("localEditor=FAIL error=\(editor.error ?? "timeout")")
            return false
        }
        return true
    }
}
