import AVKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class LocalMediaEditor {
    let library: LocalMediaLibrary
    var projects: [LocalMediaProject] = []
    var projectID: UUID?
    var itemID: UUID?
    var busy = false
    var error: String?
    var onExportActivity: ((Bool) -> Void)?
    var onExportComplete: ((LocalMediaItem) -> Void)?
    private var loaded = false
    private var pendingResult: UUID?

    init(library: LocalMediaLibrary = LocalMediaLibrary()) { self.library = library }

    var project: LocalMediaProject? { projects.first { $0.id == projectID } }
    var selected: LocalMediaItem? { project?.items.first { $0.id == itemID } }

    func load() async {
        guard !loaded, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            projects = try await library.load()
            projectID = projects.first?.id
            itemID = projects.first?.items.first?.id
            loaded = true
            if let id = pendingResult { selectResult(id) }
            pendingResult = nil
        } catch { self.error = error.localizedDescription }
    }

    func reveal(_ id: UUID) async {
        guard loaded else {
            pendingResult = id
            await load()
            return
        }
        selectResult(id)
    }

    private func selectResult(_ id: UUID) {
        guard let project = projects.first(where: { $0.items.contains { $0.id == id } }) else { return }
        projectID = project.id
        itemID = id
    }

    func createProject(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        work {
            let project = LocalMediaProject(name: name)
            let updated = self.projects + [project]
            try await self.library.save(updated)
            self.projects = updated
            self.projectID = project.id
            self.itemID = nil
        }
    }

    func importFiles(_ files: [URL]) {
        guard !files.isEmpty else { return }
        work {
            var updated = self.projects
            let index: Int
            if let selected = updated.firstIndex(where: { $0.id == self.projectID }) {
                index = selected
            } else {
                updated.append(LocalMediaProject(name: "첫 프로젝트"))
                index = updated.count - 1
            }
            var added: [LocalMediaItem] = []
            var failures: [String] = []
            for file in files {
                do { added.append(try await self.library.importFile(file)) }
                catch { failures.append("\(file.lastPathComponent) · \(error.localizedDescription)") }
            }
            if !added.isEmpty {
                updated[index].items += added
                do { try await self.library.save(updated) }
                catch {
                    for item in added { await self.library.discard(item) }
                    throw error
                }
                self.projects = updated
                self.projectID = updated[index].id
                self.itemID = added.last?.id
            }
            if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
        }
    }

    func export(_ operation: LocalMediaOperation, item: LocalMediaItem) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        work {
            self.onExportActivity?(true)
            defer { self.onExportActivity?(false) }
            let result = try await self.library.export(operation, from: item)
            var updated = self.projects
            updated[index].items.append(result)
            do { try await self.library.save(updated) }
            catch { await self.library.discard(result); throw error }
            self.projects = updated
            self.itemID = result.id
            self.onExportComplete?(result)
        }
    }

    func saveCopy(_ item: LocalMediaItem, to url: URL) {
        work { try await self.library.saveCopy(item, to: url) }
    }

    func remove(_ item: LocalMediaItem) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        work {
            var updated = self.projects
            updated[index].items.removeAll { $0.id == item.id }
            try await self.library.save(updated)
            self.projects = updated
            if self.itemID == item.id { self.itemID = nil }
            await self.library.discard(item)
        }
    }

    private func work(_ perform: @escaping @MainActor () async throws -> Void) {
        guard loaded, !busy else { return }
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do { try await perform() }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct LocalMediaView: View {
    @Bindable var editor: LocalMediaEditor
    @State private var projectName = ""
    @State private var addingProject = false
    @State private var itemToRemove: LocalMediaItem?
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("로컬 편집", systemImage: "scissors").font(.headline)
                Spacer()
                if editor.busy { ProgressView().controlSize(.small).accessibilityLabel("파일 처리 중") }
                Button("새 프로젝트", systemImage: "folder.badge.plus") { addingProject = true }
                Button("가져오기", systemImage: "plus", action: chooseFiles).buttonStyle(.borderedProminent)
            }.padding().disabled(editor.busy)
            Divider()
            HStack(spacing: 0) {
                sidebar.frame(width: 234)
                Divider()
                if let item = editor.selected {
                    LocalMediaInspector(item: item, editor: editor).id(item.id)
                } else {
                    ContentUnavailableView {
                        Label("파일을 선택하거나 추가", systemImage: "film.stack")
                    } description: {
                        Text("Finder에서 영상·이미지·오디오를 드래그")
                    } actions: {
                        if editor.project?.items.isEmpty != false {
                            Button("샘플 가져오기") { editor.importFiles(DemoMedia.allCases.compactMap(\.url)) }
                        }
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.disabled(editor.busy)
        }
        .background(BunnyTheme.background)
        .overlay {
            if targeted { RoundedRectangle(cornerRadius: 10).strokeBorder(BunnyTheme.accent, lineWidth: 2).allowsHitTesting(false) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !editor.busy, !files.isEmpty else { return false }
            editor.importFiles(files)
            return true
        } isTargeted: { targeted = $0 }
        .task { await editor.load() }
        .alert("새 프로젝트", isPresented: $addingProject) {
            TextField("프로젝트 이름", text: $projectName)
            Button("취소", role: .cancel) { projectName = "" }
            Button("만들기") { editor.createProject(projectName); projectName = "" }
                .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("파일 처리 오류", isPresented: Binding(get: { editor.error != nil }, set: { if !$0 { editor.error = nil } })) {
            Button("확인", role: .cancel) { editor.error = nil }
        } message: { Text(editor.error ?? "") }
        .confirmationDialog("보관함에서 파일을 제거할까요?", isPresented: Binding(
            get: { itemToRemove != nil }, set: { if !$0 { itemToRemove = nil } }
        ), titleVisibility: .visible) {
            Button("제거", role: .destructive) {
                if let itemToRemove { editor.remove(itemToRemove) }
                itemToRemove = nil
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("프로젝트", selection: Binding(get: { editor.projectID }, set: { id in
                editor.projectID = id
                editor.itemID = editor.project?.items.first?.id
            })) {
                if editor.projects.isEmpty { Text("프로젝트 없음").tag(nil as UUID?) }
                ForEach(editor.projects) { Text($0.name).tag(Optional($0.id)) }
            }.padding(12)
            List(selection: $editor.itemID) {
                ForEach(editor.project?.items ?? []) { item in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).lineLimit(1)
                            if item.isResult { Text("편집 결과").font(.caption).foregroundStyle(BunnyTheme.muted) }
                        }
                    } icon: { Image(systemName: item.kind.symbol) }
                    .tag(item.id)
                    .contextMenu { Button("보관함에서 제거…") { itemToRemove = item } }
                }
            }.scrollContentBackground(.hidden)
        }.background(BunnyTheme.surface)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie, .audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { response in
            if response == .OK { editor.importFiles(panel.urls) }
        }
    }
}

private struct LocalMediaInspector: View {
    let item: LocalMediaItem
    let editor: LocalMediaEditor
    @State private var player: AVPlayer?
    @State private var image: NSImage?
    @State private var duration: Double?
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var width = 1080
    @State private var height = 1080

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(item.name).font(.headline).lineLimit(1)
                Spacer()
                Button("다른 이름으로 저장…", systemImage: "square.and.arrow.down", action: saveCopy)
            }
            Group {
                if let image { Image(nsImage: image).resizable().scaledToFit() }
                else if let player { VideoPlayer(player: player) }
                else { Image(systemName: item.kind.symbol).font(.largeTitle) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            controls
        }
        .padding(18)
        .task { await preparePreview() }
        .onDisappear { player?.pause() }
    }

    @ViewBuilder private var controls: some View {
        switch item.kind {
        case .video:
            HStack(spacing: 12) {
                timingField("시작(초)", value: $start)
                timingField("끝(초)", value: $end)
                Button("구간 미리보기") {
                    guard let player else { return }
                    let target = CMTime(seconds: start, preferredTimescale: 600)
                    player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    player.play()
                }.disabled(!validRange)
                Button("전체 재생") {
                    player?.currentItem?.forwardPlaybackEndTime = .invalid
                    player?.seek(to: .zero)
                    player?.play()
                }
                Spacer()
                Button("오디오 추출") { editor.export(.extractAudio, item: item) }
                Button("자르기") { editor.export(.trim(start: start, end: end), item: item) }
                    .buttonStyle(.borderedProminent).disabled(!validRange)
            }
        case .image:
            HStack(spacing: 10) {
                LabeledContent("가로(px)") { TextField("가로", value: $width, format: .number).labelsHidden() }
                    .frame(width: 125)
                LabeledContent("세로(px)") { TextField("세로", value: $height, format: .number).labelsHidden() }
                    .frame(width: 125)
                Text("비율 유지 · 투명 여백").font(.caption).foregroundStyle(BunnyTheme.muted)
                Spacer()
                Button("PNG 변환") { editor.export(.resize(width: width, height: height), item: item) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!(1...8192).contains(width) || !(1...8192).contains(height) || image == nil)
            }
        case .audio:
            if let player {
                HStack {
                    Button("재생", systemImage: "play.fill") { player.play() }
                    Button("일시 정지", systemImage: "pause.fill") { player.pause() }
                }
            }
        }
    }

    private var validRange: Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start && end <= (duration ?? 0)
    }

    private func timingField(_ label: String, value: Binding<Double>) -> some View {
        LabeledContent(label) {
            TextField(label, value: value, format: .number.precision(.fractionLength(0...3)))
                .labelsHidden()
        }.frame(width: 110)
    }

    private func preparePreview() async {
        let url = editor.library.url(for: item)
        if item.kind == .image {
            image = NSImage(contentsOf: url)
            return
        }
        let asset = AVURLAsset(url: url)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        if let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0 {
            duration = length
            end = length
        }
    }

    private func saveCopy() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        if let type = UTType(filenameExtension: editor.library.url(for: item).pathExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.begin { response in
            if response == .OK, let url = panel.url { editor.saveCopy(item, to: url) }
        }
    }
}
