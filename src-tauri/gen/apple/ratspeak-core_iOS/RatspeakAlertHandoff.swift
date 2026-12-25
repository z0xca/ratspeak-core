import Foundation
import Security
import UIKit
import UserNotifications

/// Hands the alerts the tunnel posts for another app back to it (`ClientAlertCategory`): a tap opens the
/// alert's link, Answer, Call back and Message open theirs, and Decline, which iOS runs with this app in the
/// background, asks the tunnel's host and opens nothing. A hand-off draws nothing of this app's own: the
/// launch screen covers it until the link has opened, so the person goes from the alert to Ratspeak. It
/// sits in front of the notification delegate already in place
/// (tauri-plugin-notification's, where that plugin runs) and passes every other alert to it. The shell
/// (`ratspeak_shell::ios_host`) calls these class methods by name through the Objective-C runtime.
@objc(RatspeakAlertHandoff)
final class RatspeakAlertHandoff: NSObject, UNUserNotificationCenterDelegate {
    private static let shared = RatspeakAlertHandoff()
    /// The delegate it stands in front of, kept alive here since the center holds its delegate weakly.
    private var wrapped: UNUserNotificationCenterDelegate?
    /// The link waiting for this app to become active, as after a tap that launched it.
    private var waiting: URL?
    private var activation: NSObjectProtocol?
    /// The launch screen over this app's page while a hand-off is under way.
    private var cover: UIWindow?
    private var handing = false
    /// Launched: the cover is up from the scene's first frame until the tap arrives or `launchWait` passes.
    private var launching = false
    /// How long the cover stays once the link opened, while the other app comes in front.
    private static let coverAfterOpen: TimeInterval = 0.5
    /// How long a launch waits under the cover for a tap that launched it, which iOS may deliver after the
    /// app is active.
    private static let launchWait: TimeInterval = 0.3

    /// On the main thread before launching finishes, so a tap that launched the app reaches it.
    @objc static func install() {
        let center = UNUserNotificationCenter.current()
        if let current = center.delegate, current !== shared { shared.wrapped = current }
        center.delegate = shared
        ClientAlertCategory.register(with: center)
        shared.activation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in shared.activated() }
        // A launch is covered from its first frame, since the tap that launched it may arrive later; a scene
        // that comes forward for a waiting hand-off is covered before it draws.
        NotificationCenter.default.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) {
            note in
            shared.launching = true
            shared.coverPage(note.object as? UIWindowScene)
        }
        NotificationCenter.default.addObserver(
            forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main
        ) { note in
            if shared.waiting != nil { shared.coverPage(note.object as? UIWindowScene) }
        }
    }

    /// iOS asks the person once; later calls answer from what they chose.
    @objc static func requestPermission() -> Bool {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        return true
    }

    /// What iOS holds for this app's alerts: 0 not asked yet, 1 denied, 2 allowed, -1 unknown. Waits at
    /// most about 2 s for the center, and never on the main thread.
    @objc static func permissionStatus() -> Int {
        guard !Thread.isMainThread else { return -1 }
        let read = DispatchSemaphore(value: 0)
        let reply = Reply()
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            reply.code = code(settings.authorizationStatus)
            read.signal()
        }
        guard read.wait(timeout: .now() + .seconds(2)) == .success else { return -1 }
        return reply.code
    }

    /// Asks as `requestPermission` does and returns once the person has answered, with
    /// `permissionStatus`'s codes; never on the main thread.
    @objc static func requestPermissionAndWait() -> Int {
        guard !Thread.isMainThread else { return -1 }
        let answered = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            answered.signal()
        }
        guard answered.wait(timeout: .now() + .seconds(300)) == .success else { return -1 }
        return permissionStatus()
    }

    private static func code(_ status: UNAuthorizationStatus) -> Int {
        switch status {
        case .notDetermined: return 0
        case .denied: return 1
        case .authorized, .provisional, .ephemeral: return 2
        @unknown default: return -1
        }
    }

    /// Opens `link` once this app is active.
    @objc static func openLink(_ link: String) -> Bool {
        guard let url = URL(string: link), url.scheme != nil else { return false }
        DispatchQueue.main.async { shared.open(url) }
        return true
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard ClientAlertCategory.owns(notification) else {
            if let present = wrapped?.userNotificationCenter(_:willPresent:withCompletionHandler:) {
                present(center, notification, completionHandler)
            } else {
                completionHandler([])
            }
            return
        }
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard ClientAlertCategory.owns(response.notification) else {
            if let receive = wrapped?.userNotificationCenter(_:didReceive:withCompletionHandler:) {
                receive(center, response, completionHandler)
            } else {
                completionHandler()
            }
            return
        }
        let info = response.notification.request.content.userInfo
        let link = { (key: String) in (info[key] as? String).flatMap(URL.init(string:)) }
        let message = response.notification.request.content.categoryIdentifier == ClientAlertCategory.message.rawValue
        // A message alert tapped or swiped away was seen: the host starts its count over.
        let seen = { (then: @escaping () -> Void) in
            guard message, let id = info[ClientAlertCategory.alertIdKey] as? String else { return then() }
            RatspeakTunnelControl.alertAction(id: id, action: ClientAlertCategory.seenAction, done: then)
        }
        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            if let tap = link(ClientAlertCategory.tapKey) { DispatchQueue.main.async { self.open(tap) } }
            seen(completionHandler)
        case UNNotificationDismissActionIdentifier:
            seen(completionHandler)
        case ClientAlertCategory.answerAction:
            if let answer = link(ClientAlertCategory.answerKey) ?? link(ClientAlertCategory.tapKey) {
                DispatchQueue.main.async { self.open(answer) }
            }
            completionHandler()
        case ClientAlertCategory.callBackAction, ClientAlertCategory.messageAction:
            let key = response.actionIdentifier == ClientAlertCategory.callBackAction
                ? ClientAlertCategory.callBackKey : ClientAlertCategory.messageKey
            if let target = link(key) ?? link(ClientAlertCategory.tapKey) {
                DispatchQueue.main.async { self.open(target) }
            }
            completionHandler()
        case ClientAlertCategory.declineAction:
            guard let id = info[ClientAlertCategory.alertIdKey] as? String else { return completionHandler() }
            RatspeakTunnelControl.alertAction(id: id, action: ClientAlertCategory.declineAction) {
                completionHandler()
            }
        default:
            completionHandler()
        }
    }

    // MARK: On the main thread

    private func open(_ url: URL) {
        guard UIApplication.shared.applicationState == .active else {
            // Launched or brought back by the alert: the cover goes up before the page is seen.
            waiting = url
            coverPage()
            return
        }
        // Tapped over this app's own page: the page goes under the launch screen for the hand-off too.
        coverPage()
        hand(url)
    }

    private func activated() {
        let link = waiting
        waiting = nil
        if let link {
            launching = false
            coverPage()
            hand(link)
        } else if launching {
            launching = false
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchWait) {
                if self.waiting == nil && !self.handing { self.uncover() }
            }
        } else if !handing {
            // A hand-off the person never finished (Face ID cancelled) leaves no cover behind.
            uncover()
        }
    }

    private func hand(_ url: URL) {
        handing = true
        UIApplication.shared.open(RatspeakLinkGrant.granted(url)) { opened in
            DispatchQueue.main.asyncAfter(deadline: .now() + (opened ? Self.coverAfterOpen : 0)) {
                self.handing = false
                self.uncover()
            }
        }
    }

    private func coverPage(_ connecting: UIWindowScene? = nil) {
        guard cover == nil,
              let scene = connecting
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        // Builds without a compiled LaunchScreen.storyboard (no Xcode/ibtool) use a plain cover.
        let launch: UIStoryboard? = Bundle.main.path(forResource: "LaunchScreen", ofType: "storyboardc") == nil
            ? nil : UIStoryboard(name: "LaunchScreen", bundle: nil)
        window.rootViewController = launch?.instantiateInitialViewController() ?? UIViewController()
        window.isHidden = false
        cover = window
    }

    private func uncover() {
        cover?.isHidden = true
        cover = nil
    }
}

/// Any app can open `ratspeak://`, so Ratspeak acts on a link that rings, answers or places a call, or
/// starts the Move, only with this app's grant (Ratspeak's `ios_alerts/link_grant.rs`): a random token
/// written beside the link in the App Group just before it opens, single-use and valid for a minute,
/// and added as the link's last `auth` pair. Without one Ratspeak only navigates.
enum RatspeakLinkGrant {
    static func granted(_ url: URL) -> URL {
        guard acts(url), let file = RatspeakShared.library?.appendingPathComponent("link-grant.json") else {
            return url
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return url }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let link = url.absoluteString
        let record: [String: Any] = ["token": token, "link": link, "created": Date().timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: record) else { return url }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            return url
        }
        return URL(string: link + (url.query == nil ? "?" : "&") + "auth=" + token) ?? url
    }

    /// Call back, Answer, a ringing call's tap and the Move; a message's or missed call's tap only navigates.
    static func acts(_ url: URL) -> Bool {
        guard url.scheme == "ratspeak" else { return false }
        switch url.host {
        case "call", "answer", "move":
            return true
        case "open":
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            return items?.first(where: { $0.name == "kind" })?.value == "call"
        default:
            return false
        }
    }
}

/// The center's answer, handed to the thread waiting for it.
private final class Reply {
    var code = -1
}
