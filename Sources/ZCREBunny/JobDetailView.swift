// 기능 분류: 작업 상태를 웹 창 없이 확인하고 완료 결과로 연결하는 네이티브 상세 화면
import SwiftUI
import ZCRECore

enum JobPresentation: Equatable {
    case detail, result, demoResult

    static func destination(for job: GenerationJob, demo: Bool, workspace: String) -> Self {
        guard job.status == .succeeded else { return .detail }
        return demo && workspace == "demo" ? .demoResult : .result
    }
}

struct JobDetailView: View {
    @Bindable var store: CompanionStore
    let job: GenerationJob
    let workspace: String

    private var current: GenerationJob? {
        guard store.snapshot?.workspaceKey == workspace else { return nil }
        return store.snapshot?.jobs.first { $0.id == job.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                Image(systemName: job.symbol)
                    .font(.system(size: 25))
                    .frame(width: 58, height: 58)
                    .background(BunnyTheme.elevated, in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 5) {
                    Text(job.workName).font(.title2.bold())
                    Text(job.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(BunnyTheme.muted)
                }
            }

            if let current {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label(current.status.label, systemImage: statusSymbol(current.status))
                            .font(.title3.bold())
                            .foregroundStyle(current.status == .failed ? .orange : BunnyTheme.accent)
                        Spacer()
                        if current.status.isActive { ProgressView().controlSize(.small) }
                    }
                    Divider()
                    HStack {
                        Text("시작").foregroundStyle(BunnyTheme.muted)
                        Spacer()
                        Text(current.createdAt, style: .relative)
                    }.font(.subheadline)
                    if let fetchedAt = store.snapshot?.fetchedAt {
                        HStack {
                            Text("상태 확인").foregroundStyle(BunnyTheme.muted)
                            Spacer()
                            Text(fetchedAt, style: .relative)
                        }.font(.subheadline)
                    }
                }
                .padding(20)
                .background(BunnyTheme.surface, in: RoundedRectangle(cornerRadius: 14))

                if store.isStale {
                    Label("갱신 지연 · 마지막 확인 상태", systemImage: "wifi.exclamationmark")
                        .font(.caption).foregroundStyle(.orange)
                }
                Spacer()
                HStack {
                    if current.status == .succeeded {
                        Button("결과 미리보기") { store.showJob?(current) }
                    } else if store.isDemo && current.status.isActive {
                        Button("완료 알림 체험") { store.simulateCompletion() }
                    } else if !store.isDemo {
                        Button("웹에서 열기") {
                            ZCREWorkspaceController.shared.show(url: JobResultLink.url(for: current), title: current.workName)
                        }
                    }
                    Spacer()
                    if !store.isDemo {
                        Button("새로고침") { store.refreshSoon() }
                            .disabled(store.isRefreshing)
                    }
                }.buttonStyle(ZCREButtonStyle())
            } else {
                Text("작업 확인 불가 · 계정 변경")
                    .foregroundStyle(BunnyTheme.muted)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 600, height: 660)
        .background(BunnyTheme.background)
        .foregroundStyle(BunnyTheme.foreground)
        .preferredColorScheme(.dark)
        .onChange(of: current?.status) { _, status in
            guard status == .succeeded, let current else { return }
            store.showJob?(current)
        }
    }

    private func statusSymbol(_ status: JobStatus) -> String {
        switch status {
        case .queued: "clock"
        case .running: "sparkles"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .cancelled: "xmark.circle.fill"
        case .unknown: "questionmark.circle"
        }
    }
}
