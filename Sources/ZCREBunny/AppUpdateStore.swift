// 기능 분류: GitHub 배포본 업데이트 감지 · 설치 파일 무결성 확인 · 스토어 경로 분리
import AppKit
import CryptoKit
import Foundation
import Observation
import ZCRECore
#if canImport(Sparkle)
import Sparkle
#endif

struct AppRelease: Decodable, Equatable {
    struct Asset: Decodable, Equatable {
        let name: String
        let size: Int64
        let digest: String?
        let browserDownloadURL: URL
        enum CodingKeys: String, CodingKey { case name, size, digest; case browserDownloadURL = "browser_download_url" }
    }
    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    enum CodingKeys: String, CodingKey { case draft, prerelease, assets; case tagName = "tag_name" }

    // 정식 숫자 버전만 비교한다. 같은 버전의 재업로드·시험판으로 자동 전환하지 않는다.
    static func version(_ text: String) -> [Int]? {
        let value = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        return numbers.count == 3 ? numbers : nil
    }
    func isNewer(than current: String) -> Bool {
        guard !draft, !prerelease, let candidate = Self.version(tagName), let installed = Self.version(current) else { return false }
        return installed.lexicographicallyPrecedes(candidate)
    }
    /// 다운로드가 끝난 파일을 작은 청크로 검사한다. 크기/해시가 다르면 설치에 사용하지 않는다.
    static func verifyInstaller(_ url: URL, asset: Asset) throws -> Bool {
        let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard bytes?.int64Value == asset.size, let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71 else { return false }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation(); hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == String(digest.dropFirst(7)).lowercased()
    }
    func macAsset(architecture: String) -> Asset? {
        assets.filter { asset in
            let url = asset.browserDownloadURL
            let digest = asset.digest ?? ""
            return asset.name.hasPrefix("ZCRE-Supporter-") && asset.name.contains("-macOS-") && asset.name.hasSuffix(".dmg") &&
                (asset.name.contains("-universal") || asset.name.contains("-\(architecture)")) &&
                asset.size > 0 && asset.size <= 1_073_741_824 && digest.hasPrefix("sha256:") && digest.count == 71 &&
                digest.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) &&
                url.scheme == "https" && url.host == "github.com" && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil &&
                url.path.hasPrefix("/datell1357/zcre-supporter/releases/download/\(tagName)/") && url.lastPathComponent == asset.name
        }.sorted { ($0.name.contains("-universal") ? 0 : 1) < ($1.name.contains("-universal") ? 0 : 1) }.first
    }
}

struct AppUpdateMenuState: Equatable {
    enum Action: Equatable { case none, download, install, openRelease, openStore }
    let title: String
    let action: Action
    var isEnabled: Bool { action != .none }

    /// 상단 바 우클릭 메뉴는 현재 설치 파일 상태까지 합쳐 한 번에 누를 수 있는 다음 동작을 보여준다.
    static func resolve(
        currentVersion: String,
        release: AppRelease?,
        hasInstaller: Bool,
        hasAsset: Bool,
        isChecking: Bool,
        isDownloading: Bool,
        isAppStore: Bool
    ) -> Self {
        let installed = currentVersion.hasPrefix("v") ? currentVersion : "v\(currentVersion)"
        if isAppStore {
            return Self(title: "App Store 업데이트(\(installed))", action: .openStore)
        }
        if isDownloading {
            return Self(title: "업데이트 다운로드 중…", action: .none)
        }
        if isChecking {
            return Self(title: "업데이트 확인 중…", action: .none)
        }
        if hasInstaller, let release {
            return Self(title: "\(release.tagName) 설치 파일 열기", action: .install)
        }
        if let release, release.isNewer(than: currentVersion) {
            return hasAsset
                ? Self(title: "\(release.tagName) 업데이트 다운로드", action: .download)
                : Self(title: "\(release.tagName) 릴리즈 보기", action: .openRelease)
        }
        return Self(title: "최신 버전(\(installed))", action: .none)
    }
}

@MainActor @Observable
final class AppUpdateStore {
    static let releasesURL = URL(string: "https://github.com/datell1357/zcre-supporter/releases/latest")!
    let isAppStore: Bool
    var automatic: Bool {
        didSet {
            defaults.set(automatic, forKey: "automaticUpdateChecks")
            if automatic { start() } else { loop?.cancel(); loop = nil }
        }
    }
    private(set) var release: AppRelease?
    private(set) var isChecking = false
    private(set) var retryAt: Date?
    private(set) var isDownloading = false
    private(set) var installer: URL?
    private(set) var message = "새 버전은 12시간 간격으로 확인해요"
    @ObservationIgnored private let currentVersion: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var download: Task<Void, Never>?
    @ObservationIgnored private var relaunchProcess: Process?
    @ObservationIgnored private var nextRequest: TimeInterval = 0
    @ObservationIgnored private var nextAutomatic: TimeInterval = 0
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let uptime: () -> TimeInterval
    #if canImport(Sparkle)
    @ObservationIgnored private var updaterController: SPUStandardUpdaterController?
    #endif
    @ObservationIgnored var networkAvailable: () -> Bool = { true }
    @ObservationIgnored var didFindUpdate: (() -> Void)?

    init(defaults: UserDefaults = .standard, isAppStore: Bool? = nil, currentVersion: String = AppInfo.version,
         session: URLSession = .shared, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.session = session
        self.uptime = uptime
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.isAppStore = isAppStore ?? (Bundle.main.object(forInfoDictionaryKey: "ZCREDistribution") as? String == "app-store" || Bundle.main.appStoreReceiptURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        automatic = defaults.object(forKey: "automaticUpdateChecks") as? Bool ?? true
        if self.isAppStore { message = "App Store에서 업데이트를 관리해요" }
    }
    var asset: AppRelease.Asset? {
        #if arch(arm64)
        release?.macAsset(architecture: "arm64")
        #else
        release?.macAsset(architecture: "x86_64")
        #endif
    }
    var menuState: AppUpdateMenuState {
        .resolve(
            currentVersion: currentVersion,
            release: release,
            hasInstaller: installer != nil,
            hasAsset: asset != nil,
            isChecking: isChecking,
            isDownloading: isDownloading,
            isAppStore: isAppStore
        )
    }
    /// 시작 시 한 번, 이후 12시간마다 확인한다. 계정·작업 정보는 보내지 않는다.
    func start() {
        guard !isAppStore, automatic, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                do { try await Task.sleep(for: .seconds(43_200)) } catch { return }
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil; download?.cancel(); download = nil }

    func check(manual: Bool = false) async {
        guard !isAppStore, !isChecking, networkAvailable() else { return }
        let allowed = manual ? nextRequest : max(nextRequest, nextAutomatic)
        let now = uptime()
        guard now >= allowed else {
            if manual {
                let retry = Date.now.addingTimeInterval(allowed - now)
                retryAt = retry
                message = "다음 확인 · \(retry.formatted(date: .omitted, time: .standard)) 이후"
            }
            return
        }
        isChecking = true; nextRequest = now + 60; retryAt = nil
        defer { isChecking = false }
        let started = ProcessInfo.processInfo.systemUptime
        var outcome = DiagnosticOutcome.networkError
        var code: Int?
        defer { DiagnosticMetrics.shared.record(.updateCheck, started: started, outcome: outcome, status: code) }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/datell1357/zcre-supporter/releases/latest")!)
            request.timeoutInterval = 20
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            code = http.statusCode
            if http.statusCode == 403 || http.statusCode == 429 {
                outcome = .httpError
                let retry = HTTPRetryAfter.seconds(http.value(forHTTPHeaderField: "Retry-After"), relativeTo: .now)
                let wait = max(3600, min(86400, retry))
                nextRequest = uptime() + wait
                retryAt = .now.addingTimeInterval(wait)
                throw URLError(.resourceUnavailable)
            }
            guard http.statusCode == 200 else { outcome = .httpError; throw URLError(.badServerResponse) }
            guard data.count <= 1_048_576 else { throw SnapshotError.invalidResponse }
            let value = try JSONDecoder().decode(AppRelease.self, from: data)
            outcome = .success
            nextAutomatic = uptime() + 43_200
            if value.isNewer(than: currentVersion) {
                let changed = release?.tagName != value.tagName
                if changed { installer = nil }
                release = value
                message = "\(value.tagName) 업데이트가 있어요"
                if changed { didFindUpdate?() }
            } else { release = nil; installer = nil; message = "최신 버전을 사용 중이에요 · \(currentVersion)" }
        } catch is CancellationError { outcome = .cancelled }
        catch {
            if outcome != .httpError { outcome = DiagnosticOutcome.failure(error) }
            message = "업데이트를 확인하지 못했어요 · 잠시 후 다시 시도해 주세요"
        }
    }
    func installUpdate() {
        guard !isAppStore, networkAvailable() else { return }
        #if canImport(Sparkle)
        if updaterController == nil {
            updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        guard let updaterController, updaterController.updater.canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
        #else
        downloadUpdate()
        #endif
    }
    /// 명시적으로 누른 경우에만 다운로드한다. 파일을 교체하거나 실행 중 앱을 강제 종료하지 않는다.
    func downloadUpdate() {
        guard !isAppStore, !isDownloading, let asset else { return }
        isDownloading = true; message = "업데이트 다운로드 및 무결성 확인 중…"
        download = Task { [weak self] in
            guard let self else { return }
            defer { self.isDownloading = false; self.download = nil }
            do {
                var request = URLRequest(url: asset.browserDownloadURL); request.timeoutInterval = 300
                let (temporary, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let final = http.url, final.scheme == "https", ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(final.host ?? "") else { throw URLError(.badServerResponse) }
                // 해시는 백그라운드에서 청크 단위로 계산해 화면/모션을 막지 않는다.
                let valid = try await Task.detached(priority: .utility) {
                    try AppRelease.verifyInstaller(temporary, asset: asset)
                }.value
                try Task.checkCancellation()
                guard valid else { throw URLError(.cannotDecodeContentData) }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ZCRE-Update-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(asset.name)
                try FileManager.default.moveItem(at: temporary, to: target)
                // OS의 다운로드 출처 검사도 유지한다. 해시 검증을 Gatekeeper 대체로 사용하지 않는다.
                try (target as NSURL).setResourceValue([
                    "LSQuarantineType": "LSQuarantineTypeWebDownload",
                    "LSQuarantineAgentName": AppInfo.name,
                    "LSQuarantineDataURL": asset.browserDownloadURL,
                    "LSQuarantineOriginURL": Self.releasesURL
                ], forKey: .quarantinePropertiesKey)
                self.installer = target; self.message = "검증 완료 · 설치 파일을 열어 Applications의 앱을 교체해 주세요"
            } catch is CancellationError { self.message = "업데이트 다운로드가 취소됐어요" }
            catch { self.message = "다운로드 또는 무결성 확인에 실패했어요 · 기존 앱은 유지돼요" }
        }
    }
    /// 직접 배포본은 DMG로 앱을 교체한 뒤 새 Applications 앱을 자동으로 다시 연다.
    /// App Store 판은 설치 동작을 macOS에 맡기고 외부 프로세스를 만들지 않는다.
    func openInstallerAndRelaunch() {
        guard !isAppStore else { openDistribution(); return }
        guard let installer else { return }
        scheduleRelaunchAfterInstallation()
        NSWorkspace.shared.open(installer)
    }

    private func scheduleRelaunchAfterInstallation() {
        guard relaunchProcess?.isRunning != true else { return }
        let appName = Bundle.main.bundleURL.lastPathComponent
        let target = URL(fileURLWithPath: "/Applications", isDirectory: true).appendingPathComponent(appName)
        let oldPID = ProcessInfo.processInfo.processIdentifier
        let script = """
        old_pid="$1"
        target="$2"
        old_build="$3"
        old_version="$4"
        i=0
        while kill -0 "$old_pid" 2>/dev/null; do
          i=$((i+1))
          [ "$i" -ge 1800 ] && exit 0
          sleep 1
        done
        sleep 2
        i=0
        while [ "$i" -lt 60 ]; do
          if [ -f "$target/Contents/Info.plist" ]; then
            new_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$target/Contents/Info.plist" 2>/dev/null || true)
            new_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist" 2>/dev/null || true)
            if [ -n "$new_build" ] && { [ "$new_build" != "$old_build" ] || [ "$new_version" != "$old_version" ]; }; then
              /usr/bin/open -n "$target"
              exit 0
            fi
          fi
          i=$((i+1))
          sleep 1
        done
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = ["/bin/sh", "-c", script, "zcre-update-relaunch", String(oldPID), target.path, AppInfo.build, AppInfo.version]
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try process.run()
            relaunchProcess = process
        } catch {
            relaunchProcess = nil
        }
    }
    func openDistribution() {
        NSWorkspace.shared.open(isAppStore ? URL(string: "macappstore://showUpdatesPage")! : Self.releasesURL)
    }
}
