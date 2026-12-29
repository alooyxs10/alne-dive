import Foundation
import ImageIO
import UniformTypeIdentifiers

/// ALNE Dive inbox brain (phase 1).
///
/// Instead of a voice model, commands arrive from the owner's Muse chat:
/// the assistant writes `dive-command.json` into the public
/// `alooyxs10/alne-control` repository and this call polls it through the
/// GitHub contents API (ETag / 304, so an unchanged file costs nothing),
/// validates it strictly, and asks FlightLive to perform each gesture
/// through the exact same `perform` path the other brains use. FlightLive
/// still owns the phone: screen sharing, foreground checks and the
/// sensitive-screen gates in `deliver()` are untouched.
///
/// Command file shape:
///   {"id":"cmd-<unique>","expires_at":<unix seconds>,
///    "confirm":false,"note":"optional owner-facing summary",
///    "actions":[{"type":"open","app":"Calculator"},
///               {"type":"tap","x":0.5,"y":0.82},
///               {"type":"text","text":"hello"},
///               {"type":"enter"}]}
/// Action types: tap, hold, drag, text, enter, erase, home, spotlight,
/// switcher, open (app name), page (https URL). Coordinates are fractions
/// of the portrait screen in [0, 1), origin top-left, matching `Gesture`.
///
/// Safety rules, all enforced before anything is performed:
/// - a command id executes at most once, ever (persisted in UserDefaults);
/// - `expires_at` must be in the future and at most 10 minutes ahead;
/// - at most 20 actions, every action must map to a `Gesture` whose own
///   `valid` check passes (coordinate, duration, text length/control-char
///   and page-address limits are the existing ones, not copies);
/// - one bad action rejects the whole command; nothing runs partially
///   validated;
/// - `"confirm":true`, or a text action immediately followed by enter,
///   goes through the existing OwnerAsk approval flow first. No answer
///   within 90 seconds is a no.
/// The command file is public: it must never contain secrets.
@MainActor final class InboxCall: PhoneCall {
    /// Silent microphone sink: inbox sessions take no voice input.
    private final class SilentVoice: VoiceInput {
        private(set) var deliveredFrames: UInt = 0
        private(set) var droppedFrames: UInt = 0
        func pushPCM(_ pcm: Data) { droppedFrames += 1 }
    }

    private let silent = SilentVoice()
    var voice: any VoiceInput { silent }
    private(set) var counters = [String: Int]()
    private(set) var errors = 0
    /// Polling again after a drop is harmless: ids execute once.
    private(set) var mayRejoin = true

    var valid: (() -> Bool)?
    var clear: (() -> Bool)?
    var perform: ((Gesture) async throws -> Bool)?
    var onConnected: (() async throws -> Void)?
    var onAnswer: ((String) -> Void)?
    var onAsk: ((OwnerAsk) async -> Bool)?
    var onAsked: ((OwnerAsk) -> Void)?
    var onStep: ((SessionStep) -> Void)?
    var onFrame: (() -> Void)?
    var onError: ((FlightFault?) -> Void)?
    var onHangup: (() -> Void)?
    var onTrouble: ((String) -> Void)?

    private weak var capture: PhoneCapture?
    private var notedNoToken = false
    private var active = false
    private var closed = false
    private var etag: String?
    private var workedAt = 0.0
    private var executing = false
    private var asked: (id: UUID, yes: Bool?)?
    private var now: Double { LinkBox.clock }
    var alive: Bool { active && valid?() == true }
    /// Executing a command counts as work, so the quiet-session limit in
    /// FlightLive does not end the call mid-command. Waiting for a command
    /// does not: an idle inbox session still ends like any other call.
    var busyAt: Double { executing ? now : workedAt }

    private static let endpoint = URL(string: "https://api.github.com/repos/alooyxs10/alne-control/contents/dive-command.json")!
    private static let lastIDKey = "alne.inbox.lastCommandID"
    private static let maxActions = 20
    private static let maxHorizon: Double = 600

    private let http: URLSession = {
        let setup = URLSessionConfiguration.ephemeral
        setup.timeoutIntervalForRequest = 10
        setup.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: setup)
    }()

    func connect(account: GlideAccount, capture: PhoneCapture, earlier: String?) async throws {
        self.capture = capture
        active = true
        status("ALNE inbox: بانتظار أمر من المحادثة…")
        try await onConnected?()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            await self?.uploadScreen(commandID: "session-start", done: 0, total: 0)
        }
        while !closed, !Task.isCancelled {
            await poll()
            try? await Task.sleep(for: .seconds(4))
        }
    }

    func close() {
        closed = true
        active = false
        http.invalidateAndCancel()
    }

    /// The microphone is never armed for inbox sessions.
    func arm() {}
    func changeView(_ revision: UInt64, after time: Double) {}
    func fence() {}
    /// Typed words in the app are not commands; commands come from chat.
    func say(_ text: String) -> Bool { false }
    func answer(_ id: UUID, _ yes: Bool) {
        guard asked?.id == id, asked?.yes == nil else { return }
        asked?.yes = yes
    }

    // MARK: - Polling

    private func status(_ words: String) { onAnswer?(words) }

    private func poll() async {
        var request = URLRequest(url: Self.endpoint)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        request.setValue("ALNE-Dive", forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            if !closed { errors += 1; onTrouble?("inbox poll failed") }
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else { return }
        if httpResponse.statusCode == 304 { return }
        guard httpResponse.statusCode == 200 else {
            // 404 simply means no command file has been written yet.
            if httpResponse.statusCode != 404 { errors += 1; onTrouble?("inbox HTTP \(httpResponse.statusCode)") }
            return
        }
        if let tag = httpResponse.value(forHTTPHeaderField: "ETag") { etag = tag }
        await handle(data)
    }

    // MARK: - Validation and execution

    private struct Command {
        let id: String
        let confirm: Bool
        let note: String?
        let gestures: [Gesture]
    }

    private func reject(_ id: String?, _ reason: String) {
        counters["rejected", default: 0] += 1
        status("ALNE inbox: رُفض الأمر\(id.map { " \($0)" } ?? "") — \(reason)")
    }

    private func handle(_ data: Data) async {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { reject(nil, "صيغة غير صالحة"); return }

        // Claim the id before anything else: a command that was seen once
        // never runs again, even if it is rejected or the session drops.
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.lastIDKey) != id else { return }
        defaults.set(id, forKey: Self.lastIDKey)

        let expiry = (object["expires_at"] as? NSNumber)?.doubleValue ?? 0
        let wallNow = Date().timeIntervalSince1970
        guard expiry > wallNow, expiry <= wallNow + Self.maxHorizon else {
            reject(id, "منتهي الصلاحية أو بعيد جداً"); return
        }
        guard let rawActions = object["actions"] as? [[String: Any]],
              !rawActions.isEmpty, rawActions.count <= Self.maxActions
        else { reject(id, "عدد الأفعال غير صالح"); return }

        var gestures = [Gesture]()
        for raw in rawActions {
            guard let gesture = Self.gesture(raw), gesture.valid else {
                reject(id, "فعل غير معروف أو خارج الحدود"); return
            }
            gestures.append(gesture)
        }
        let sendsText = zip(gestures, gestures.dropFirst()).contains { pair in
            if case .text = pair.0, case .enter = pair.1 { return true }
            return false
        }
        let command = Command(
            id: id,
            confirm: (object["confirm"] as? Bool) == true || sendsText,
            note: (object["note"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) },
            gestures: gestures)
        await execute(command)
    }

    private static func number(_ raw: [String: Any], _ key: String) -> Double? {
        (raw[key] as? NSNumber)?.doubleValue
    }

    private static func gesture(_ raw: [String: Any]) -> Gesture? {
        switch raw["type"] as? String {
        case "tap":
            guard let x = number(raw, "x"), let y = number(raw, "y") else { return nil }
            return .tap(x, y)
        case "hold":
            guard let x = number(raw, "x"), let y = number(raw, "y"),
                  let seconds = number(raw, "seconds") else { return nil }
            return .hold(x, y, seconds)
        case "drag":
            guard let x = number(raw, "x"), let y = number(raw, "y"),
                  let x2 = number(raw, "x2"), let y2 = number(raw, "y2"),
                  let seconds = number(raw, "seconds") else { return nil }
            return .drag(x, y, x2, y2, seconds)
        case "text":
            guard let text = raw["text"] as? String else { return nil }
            return .text(text)
        case "enter": return .enter
        case "erase": return .erase
        case "home": return .home
        case "spotlight": return .spotlight
        case "switcher": return .switcher
        case "open":
            guard let app = raw["app"] as? String else { return nil }
            return .open(app)
        case "page":
            guard let url = raw["url"] as? String, url.hasPrefix("https://") else { return nil }
            return .page(url)
        default:
            return nil
        }
    }

    private func execute(_ command: Command) async {
        if command.confirm {
            let approved = await consent(note: command.note)
            guard approved else {
                counters["refused", default: 0] += 1
                status("ALNE inbox: لم يُنفَّذ الأمر \(command.id) — بلا موافقة")
                return
            }
        }
        executing = true
        workedAt = now
        defer { executing = false; workedAt = now }
        status("ALNE inbox: تنفيذ الأمر \(command.id) (\(command.gestures.count) فعل)…")
        var done = 0
        for gesture in command.gestures {
            guard active, !closed, let perform else { break }
            // A command can arrive while the session is still connecting;
            // keep trying until the phone is ready or the window closes.
            let deadline = now + 40
            var performed = false
            while active, !closed, now < deadline {
                do {
                    if try await perform(gesture) { performed = true; break }
                } catch {
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
            if performed { done += 1 } else { break }
            workedAt = now
            try? await Task.sleep(for: .milliseconds(350))
        }
        counters["commands", default: 0] += 1
        counters["actions", default: 0] += done
        if done == command.gestures.count {
            onStep?(.success)
            status("ALNE inbox: نُفِّذ الأمر \(command.id) كاملاً. بانتظار أمر جديد…")
        } else {
            onStep?(.failed)
            status("ALNE inbox: توقف الأمر \(command.id) بعد \(done) من \(command.gestures.count) فعل")
        }
        try? await Task.sleep(for: .seconds(1.5))
        await uploadScreen(commandID: command.id, done: done, total: command.gestures.count)
    }

    // MARK: - Screenshot return (private repo only)

    private static let resultsRepo = "alooyxs10/alne-dive-results"
    static let tokenKey = "alne.inbox.token"

    private func uploadScreen(commandID: String, done: Int, total: Int) async {
        guard active, !closed else { return }
        let token = (UserDefaults.standard.string(forKey: Self.tokenKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            if !notedNoToken {
                notedNoToken = true
                status("ALNE inbox: لا يوجد توكن لقطة الشاشة — أضفه من الإعدادات")
            }
            return
        }
        guard let frame = capture?.latestFrame, let jpeg = Self.jpeg(frame) else { return }
        let result: [String: Any] = ["command_id": commandID, "done": done, "total": total,
                                     "at": Date().timeIntervalSince1970]
        let resultData = (try? JSONSerialization.data(withJSONObject: result)) ?? Data()
        let okScreen = await put(path: "screen.jpg", data: jpeg, token: token)
        _ = await put(path: "result.json", data: resultData, token: token)
        if okScreen { status("ALNE inbox: أُرسلت لقطة الشاشة") }
    }

    private func put(path: String, data: Data, token: String) async -> Bool {
        let url = URL(string: "https://api.github.com/repos/\(Self.resultsRepo)/contents/\(path)")!
        var sha: String?
        var get = URLRequest(url: url)
        get.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        get.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        get.setValue("ALNE-Dive", forHTTPHeaderField: "User-Agent")
        if let (body, response) = try? await http.data(for: get),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            sha = object["sha"] as? String
        }
        var payload: [String: Any] = ["message": "ALNE Dive screen \(path)",
                                      "content": data.base64EncodedString()]
        if let sha { payload["sha"] = sha }
        var put = URLRequest(url: url)
        put.httpMethod = "PUT"
        put.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        put.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        put.setValue("ALNE-Dive", forHTTPHeaderField: "User-Agent")
        put.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (_, response) = try? await http.data(for: put),
              let code = (response as? HTTPURLResponse)?.statusCode else { return false }
        return code == 200 || code == 201
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        var source = image
        if image.width > 800 {
            let scale = 800.0 / Double(image.width)
            let width = 800, height = max(1, Int(Double(image.height) * scale))
            if let context = CGContext(data: nil, width: width, height: height,
                                       bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                if let scaled = context.makeImage() { source = scaled }
            }
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, source,
            [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The existing OwnerAsk flow: only the owner answers, on this phone,
    /// and no answer within 90 seconds is a no.
    private func consent(note: String?) async -> Bool {
        let request = OwnerAsk(["title": note ?? "Run the command from your Muse chat on this screen?"])
        asked = (request.id, nil)
        defer { asked = nil; onAsked?(request) }
        guard await onAsk?(request) == true else { return false }
        let end = now + 90
        while asked?.yes == nil, now < end, active, !closed, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return asked?.yes == true && active && !closed
    }
}
