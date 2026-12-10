import Foundation
import Testing
@testable import ZCREBunny

@Test @MainActor func completedSystemNotificationOpensTheMatchingJob() {
    let store = CompanionStore(preferences: Preferences(), notifications: NotificationService(enabled: false))
    store.enterDemo()
    store.simulateCompletion()
    guard let alert = store.alerts.first(where: { $0.source == .notification && $0.kind == .completed }) else {
        Issue.record("완료 알림이 만들어지지 않음")
        return
    }
    var openedJobID: String?
    var openedAlerts = false
    store.showJob = { openedJobID = $0.id }
    store.openAlerts = { openedAlerts = true }

    store.openNotification(identifier: alert.id.uuidString)

    #expect(openedJobID == "demo-video")
    #expect(!openedAlerts)
    #expect(store.alerts.first(where: { $0.id == alert.id })?.isRead == true)
}

@Test @MainActor func unknownOrNonJobNotificationFallsBackToRecentAlerts() {
    let store = CompanionStore(preferences: Preferences(), notifications: NotificationService(enabled: false))
    store.enterDemo()
    var openedAlerts = 0
    store.openAlerts = { openedAlerts += 1 }

    store.openNotification(identifier: UUID().uuidString)

    #expect(openedAlerts == 1)
}
