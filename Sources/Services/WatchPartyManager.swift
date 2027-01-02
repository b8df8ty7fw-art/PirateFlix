import Foundation
import Combine

struct WatchPartyMedia: Equatable, Hashable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let episodeId: String?

    func toPreview() -> MetaPreview {
        let baseId = String(id.split(separator: ":").first ?? Substring(id))
        let safePoster = (poster?.isEmpty == false) ? poster : "https://images.metahub.space/poster/medium/\(baseId)/img"
        return MetaPreview(
            id: baseId,
            type: type == "series" ? "series" : "movie",
            name: name.isEmpty ? baseId : name,
            poster: safePoster,
            background: "https://images.metahub.space/background/medium/\(baseId)/img",
            description: nil,
            releaseInfo: nil,
            imdbRating: nil,
            genres: nil
        )
    }
}

struct WatchPartyMember: Identifiable, Equatable {
    let id: String
    let name: String
    let isHost: Bool
    let lastSeen: Date
}

struct WatchPartyChatItem: Identifiable, Equatable {
    let id = UUID()
    let author: String
    let text: String
    let isSystem: Bool
}

struct WatchPartyRemoteControl: Equatable {
    let nonce: UUID
    let action: String
    let positionSec: Double
    let playing: Bool
    let senderName: String
    let forceSeek: Bool
}

struct WatchPartyFloatingReaction: Equatable {
    let nonce: UUID
    let emoji: String
    let author: String
}

struct WatchPartyRelayInfo: Equatable, Hashable {
    let relayUrl: String
    let relayStartOffset: Double
    let relayDuration: Double
    let relaySubUrl: String?
    let relayServer: String
    let relayVersion: Int64
    let relayTitle: String
    let relayEpId: String?
}

@MainActor
final class WatchPartyManager: ObservableObject {
    static let shared = WatchPartyManager()

    private let relayBase = "https://ntfy.envs.net"
    private let topicPrefix = "pirateflix-wp-"
    private let shareOrigin = "https://b8df8ty7fw-art.github.io/PirateFlix/"
    // Serveur distant permanent HTTPS (PC éteint OK, 1 seul conteneur / 1 seule IP pour AllDebrid)
    static let remoteHttpsRelay = "https://pinceflix-hls-v3.onrender.com"

    let clientId: String = "wp_ios_\(UUID().uuidString.prefix(8).lowercased())"

    @Published private(set) var roomCode: String = ""
    @Published private(set) var isHost: Bool = false
    @Published private(set) var hostId: String = ""
    @Published private(set) var hostOnly: Bool = false
    @Published private(set) var shareHostStream: Bool = true
    @Published private(set) var isGuestMode: Bool = false
    @Published var guestDisplayName: String = ""
    @Published private(set) var remoteServerReady: Bool = false
    @Published private(set) var relayStatusText: String = "🌐 Serveur distant HTTPS prêt (PC éteint OK • 1 IP AllDebrid)"
    @Published private(set) var activeRelay: WatchPartyRelayInfo? = nil
    @Published private(set) var pendingOpenRelay: WatchPartyRelayInfo? = nil
    @Published private(set) var currentMedia: WatchPartyMedia? = nil
    @Published private(set) var statusText: String = "Prêt"
    @Published private(set) var members: [WatchPartyMember] = []
    @Published private(set) var chatMessages: [WatchPartyChatItem] = []
    @Published private(set) var remoteControl: WatchPartyRemoteControl? = nil
    @Published private(set) var pendingOpenMedia: WatchPartyMedia? = nil
    @Published private(set) var floatingReaction: WatchPartyFloatingReaction? = nil
    @Published private(set) var lastToast: (UUID, String)? = nil

    var suppressLocalUntil: Date = .distantPast
    var lastKnownHostPosSec: Double = 0
    var lastKnownHostPlaying: Bool = false

    private var streamTask: Task<Void, Never>? = nil
    private var seq: Int = 0
    private var myDisplayName: String = "Ami"
    private var lastAutoOpenedKey: String = ""
    private var lastRelaySourceUrl: String = ""
    private var relayPublishing: Bool = false

    var isActive: Bool { !roomCode.isEmpty }

    static func isAllowedRemoteRelayUrl(_ rawUrl: String?) -> Bool {
        guard let s = rawUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              s.lowercased().hasPrefix("https://"),
              !s.lowercased().contains("btih:"),
              !s.lowercased().hasPrefix("magnet:"),
              let u = URL(string: s),
              let h = u.host?.lowercased(), !h.isEmpty else { return false }
        if h == "localhost" || h == "0.0.0.0" || h.hasPrefix("127.") || h.hasPrefix("10.") || h.hasPrefix("192.168.") { return false }
        if h.hasSuffix(".trycloudflare.com") || h.hasSuffix(".workers.dev") || h.hasSuffix(".local") { return false }
        return true
    }

    func prewakeRemoteRelay() {
        Task {
            guard let url = URL(string: "\(Self.remoteHttpsRelay)/health") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 35
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                self.remoteServerReady = true
                if self.activeRelay == nil {
                    self.relayStatusText = "🛡️ Serveur distant HTTPS prêt (PC éteint OK • 1 IP AllDebrid)"
                }
            }
        }
    }

    func setShareHostStreamEnabled(_ enabled: Bool) {
        guard isHost else { return }
        shareHostStream = enabled
        if enabled {
            relayStatusText = "🛡️ Partage HTTPS distant activé (1 IP AllDebrid)"
            prewakeRemoteRelay()
        } else {
            activeRelay = nil
            lastRelaySourceUrl = ""
            relayStatusText = "Partage HTTPS désactivé (chaque membre utilise son addon)."
        }
    }

    func publishHostRemoteRelay(
        rawStreamUrl: String?,
        startSec: Double,
        langMode: String,
        title: String,
        episodeId: String?,
        externalSubUrl: String? = nil
    ) {
        guard isActive, isHost, shareHostStream else { return }
        let raw = (rawStreamUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("https://"),
              !raw.lowercased().hasPrefix(Self.remoteHttpsRelay.lowercased()) else { return }
        if relayPublishing || (raw == lastRelaySourceUrl && activeRelay != nil) { return }
        relayPublishing = true
        lastRelaySourceUrl = raw
        relayStatusText = "⏳ Préparation du flux HTTPS distant (protection AllDebrid 1 IP)..."

        Task {
            let safeStart = max(0, Int(startSec))
            let safeLang = langMode.isEmpty ? "vf" : langMode.lowercased()
            var comps = URLComponents(string: "\(Self.remoteHttpsRelay)/hls/start") ?? URLComponents()
            comps.queryItems = [
                URLQueryItem(name: "url", value: raw),
                URLQueryItem(name: "t", value: String(safeStart)),
                URLQueryItem(name: "lang", value: safeLang),
                URLQueryItem(name: "single", value: "1"),
                URLQueryItem(name: "hevc", value: "0")
            ]
            guard let reqUrl = comps.url else {
                self.relayPublishing = false
                self.lastRelaySourceUrl = ""
                return
            }
            var parsed: [String: Any]? = nil
            for attempt in 0..<2 {
                var req = URLRequest(url: reqUrl)
                req.timeoutInterval = 55
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (obj["ok"] as? Bool) == true,
                   let pl = obj["playlistUrl"] as? String, !pl.isEmpty {
                    parsed = obj
                    break
                }
                if attempt == 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            }
            self.relayPublishing = false
            guard let obj = parsed, let pPath = obj["playlistUrl"] as? String else {
                self.lastRelaySourceUrl = ""
                self.relayStatusText = "⚠️ Relais HTTPS distant occupé — lecture locale conservée."
                return
            }
            let fullPl = pPath.hasPrefix("http") ? pPath : "\(Self.remoteHttpsRelay)\(pPath)"
            var subUrl: String? = nil
            if let subs = obj["subtitleTracks"] as? [[String: Any]] {
                for s in subs {
                    if let u = s["url"] as? String, !u.isEmpty {
                        let fullS = u.hasPrefix("http") ? u : "\(Self.remoteHttpsRelay)\(u)"
                        if (s["isFrench"] as? Bool) == true { subUrl = fullS; break }
                        if subUrl == nil { subUrl = fullS }
                    }
                }
            }
            if subUrl == nil, let ext = externalSubUrl, ext.lowercased().hasPrefix("https://"),
               let enc = ext.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                subUrl = "\(Self.remoteHttpsRelay)/proxy/sub?url=\(enc)"
            }
            let info = WatchPartyRelayInfo(
                relayUrl: fullPl,
                relayStartOffset: (obj["startOffset"] as? Double) ?? Double(safeStart),
                relayDuration: (obj["duration"] as? Double) ?? 0,
                relaySubUrl: subUrl,
                relayServer: Self.remoteHttpsRelay,
                relayVersion: Int64(Date().timeIntervalSince1970 * 1000.0),
                relayTitle: title.isEmpty ? (self.currentMedia?.name ?? "Watch Party") : title,
                relayEpId: episodeId
            )
            self.activeRelay = info
            self.remoteServerReady = true
            self.relayStatusText = "🟢 Flux HTTPS distant actif • Invités sans compte OK • 1 IP AllDebrid"
            self.lastToast = (UUID(), "🛡️ Flux HTTPS distant partagé (AllDebrid protégé)")
            self.seq += 1
            var payload: [String: Any] = [
                "op": "relay",
                "hostId": self.clientId,
                "hostName": self.myDisplayName,
                "hostOnly": self.hostOnly,
                "relay": self.relayDict(info),
                "pos": max(self.lastKnownHostPosSec, Double(safeStart)),
                "playing": true,
                "seq": self.seq
            ]
            if let m = self.currentMedia { payload["media"] = self.mediaDict(m) }
            await self.publish(payload)
        }
    }

    func clearPendingOpenRelay() { pendingOpenRelay = nil }

    private init() {}

    static func generateCode() -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<6).compactMap { _ in chars.randomElement() })
    }

    static func parseShareInput(_ raw: String) -> (String, WatchPartyMedia?)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.lowercased().hasPrefix("pirateflix://wp/") {
            let tail = String(s.dropFirst("pirateflix://wp/".count)).split(separator: "?").first.map(String.init) ?? ""
            let clean = tail.uppercased().filter { $0.isLetter || $0.isNumber }
            if (4...12).contains(clean.count) { return (clean, nil) }
        }
        if s.contains("wp="), let comps = URLComponents(string: s.hasPrefix("http") ? s : "https://x.local/?\(s.trimmingCharacters(in: CharacterSet(charactersIn: "?")))") {
            let q = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            let code = (q["wp"] ?? "").uppercased().filter { $0.isLetter || $0.isNumber }
            if (4...12).contains(code.count) {
                let mid = (q["id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let media: WatchPartyMedia? = mid.isEmpty ? nil : WatchPartyMedia(
                    id: mid,
                    type: (q["t"] == "series") ? "series" : "movie",
                    name: (q["n"]?.isEmpty == false) ? q["n"]! : mid,
                    poster: nil,
                    episodeId: (q["ep"]?.isEmpty == false) ? q["ep"] : nil
                )
                return (code, media)
            }
        }
        let clean = s.uppercased().filter { $0.isLetter || $0.isNumber }
        guard (4...12).contains(clean.count) else { return nil }
        return (clean, nil)
    }

    func buildShareUrl(code: String? = nil, media: WatchPartyMedia? = nil) -> String {
        let c = code ?? roomCode
        guard !c.isEmpty else { return shareOrigin }
        var comps = URLComponents(string: shareOrigin) ?? URLComponents()
        var items = [URLQueryItem(name: "wp", value: c)]
        if let m = media ?? currentMedia {
            items.append(URLQueryItem(name: "t", value: m.type == "series" ? "series" : "movie"))
            items.append(URLQueryItem(name: "id", value: String(m.id.split(separator: ":").first ?? Substring(m.id))))
            if let ep = m.episodeId, !ep.isEmpty {
                items.append(URLQueryItem(name: "ep", value: ep))
            }
            if !m.name.isEmpty {
                items.append(URLQueryItem(name: "n", value: String(m.name.prefix(80))))
            }
        }
        comps.queryItems = items
        return comps.url?.absoluteString ?? "\(shareOrigin)?wp=\(c)"
    }

    @discardableResult
    func createRoom(media: WatchPartyMedia?, myName: String) -> String {
        let code = Self.generateCode()
        connectRoom(code: code, asHost: true, initialMedia: media, myName: myName)
        return code
    }

    @discardableResult
    func joinRoom(rawInput: String, myName: String, guestMode: Bool = false) -> Bool {
        guard let parsed = Self.parseShareInput(rawInput) else { return false }
        isGuestMode = guestMode
        if guestMode {
            let trimmed = myName.trimmingCharacters(in: .whitespacesAndNewlines)
            guestDisplayName = String((trimmed.isEmpty ? "Invité" : trimmed).prefix(24))
        }
        connectRoom(code: parsed.0, asHost: false, initialMedia: parsed.1, myName: myName)
        if let m = parsed.1, !guestMode {
            lastAutoOpenedKey = "\(m.type):\(m.id):\(m.episodeId ?? "")"
            pendingOpenMedia = m
        }
        return true
    }

    private func connectRoom(code: String, asHost: Bool, initialMedia: WatchPartyMedia?, myName: String) {
        let keepGuest = isGuestMode && !asHost
        disconnectInternal(sendBye: false)
        isGuestMode = keepGuest
        let trimmed = myName.trimmingCharacters(in: .whitespacesAndNewlines)
        myDisplayName = String((trimmed.isEmpty ? (keepGuest ? "Invité" : "Ami") : trimmed).prefix(24))
        roomCode = code
        isHost = asHost
        hostId = asHost ? clientId : ""
        hostOnly = false
        currentMedia = initialMedia
        lastAutoOpenedKey = ""
        lastRelaySourceUrl = ""
        activeRelay = nil
        if asHost && shareHostStream { prewakeRemoteRelay() }
        statusText = asHost ? "🟢 Hôte • Synchro active" : (keepGuest ? "🛡️ Mode Invité • En attente du flux HTTPS" : "🟢 Connecté • Synchro active")
        members = [WatchPartyMember(id: clientId, name: myDisplayName, isHost: asHost, lastSeen: Date())]
        chatMessages = [WatchPartyChatItem(author: "", text: asHost ? "Salle \(code) créée. Partagez le lien à vos amis !" : "Connexion à la salle \(code)...", isSystem: true)]

        let topic = "\(topicPrefix)\(code.lowercased())"
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.publish(["op": "hello"])
            while !Task.isCancelled && self.roomCode == code {
                if let url = URL(string: "\(self.relayBase)/\(topic)/json") {
                    do {
                        let (bytes, _) = try await URLSession.shared.bytes(from: url)
                        for try await line in bytes.lines {
                            if Task.isCancelled || self.roomCode != code { break }
                            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmedLine.isEmpty,
                                  let data = trimmedLine.data(using: .utf8),
                                  let outer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  let ev = outer["event"] as? String else { continue }
                            if ev == "open" {
                                Task { await self.publish(["op": "hello"]) }
                            } else if ev == "message", let inner = outer["message"] as? String, !inner.isEmpty {
                                self.handleIncoming(inner)
                            }
                        }
                    } catch {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                    }
                } else {
                    break
                }
            }
        }
    }

    func leaveRoom() {
        disconnectInternal(sendBye: true)
    }

    private func disconnectInternal(sendBye: Bool) {
        let prevCode = roomCode
        if sendBye && !prevCode.isEmpty {
            Task { await publishToCode(prevCode, ["op": "bye"]) }
        }
        streamTask?.cancel()
        streamTask = nil
        roomCode = ""
        isHost = false
        hostId = ""
        hostOnly = false
        isGuestMode = false
        activeRelay = nil
        lastRelaySourceUrl = ""
        currentMedia = nil
        members = []
        statusText = "Déconnecté"
    }

    func sendControl(action: String, posSec: Double, playing: Bool) {
        guard isActive else { return }
        if Date() < suppressLocalUntil { return }
        if hostOnly && !isHost { return }
        seq += 1
        let curSeq = seq
        Task {
            await publish([
                "op": "control",
                "action": action,
                "pos": max(0, posSec),
                "playing": playing,
                "seq": curSeq
            ])
        }
    }

    func sendStateHeartbeat(media: WatchPartyMedia?, posSec: Double, playing: Bool) {
        guard isActive else { return }
        if let media { currentMedia = media }
        upsertMember(id: clientId, name: myDisplayName, isH: isHost)
        guard isHost else { return }
        seq += 1
        let curSeq = seq
        var payload: [String: Any] = [
            "op": "state",
            "hostId": clientId,
            "hostName": myDisplayName,
            "hostOnly": hostOnly,
            "pos": max(0, posSec),
            "playing": playing,
            "seq": curSeq
        ]
        if let m = media ?? currentMedia {
            payload["media"] = mediaDict(m)
        }
        if let r = activeRelay {
            payload["relay"] = relayDict(r)
        }
        Task { await publish(payload) }
    }

    func sendReaction(_ emoji: String) {
        guard isActive else { return }
        floatingReaction = WatchPartyFloatingReaction(nonce: UUID(), emoji: emoji, author: myDisplayName)
        addChat(author: myDisplayName, text: emoji, isSystem: false)
        Task { await publish(["op": "react", "emoji": emoji]) }
    }

    func sendChat(_ text: String) {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
        guard isActive, !clean.isEmpty else { return }
        addChat(author: myDisplayName, text: clean, isSystem: false)
        Task { await publish(["op": "chat", "text": clean]) }
    }

    func requestResync() {
        guard isActive else { return }
        Task { await publish(["op": "hello"]) }
    }

    func setHostOnlyMode(_ enabled: Bool) {
        guard isActive, isHost else { return }
        hostOnly = enabled
        addChat(author: "", text: enabled ? "🔒 Contrôle réservé à l'hôte." : "🔓 Tous les membres peuvent contrôler la lecture.", isSystem: true)
        Task { await publish(["op": "hostOnly", "hostOnly": enabled]) }
    }

    func clearPendingOpenMedia() { pendingOpenMedia = nil }

    private func relayDict(_ r: WatchPartyRelayInfo) -> [String: Any] {
        var d: [String: Any] = [
            "relayUrl": r.relayUrl,
            "relayStartOffset": r.relayStartOffset,
            "relayDuration": r.relayDuration,
            "relaySubUrl": r.relaySubUrl ?? "",
            "relayServer": r.relayServer,
            "relayVersion": r.relayVersion,
            "relayTitle": r.relayTitle
        ]
        if let ep = r.relayEpId, !ep.isEmpty { d["relayEpId"] = ep }
        return d
    }

    private func parseRelayDict(_ d: [String: Any]?) -> WatchPartyRelayInfo? {
        guard let d,
              let u = (d["relayUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isAllowedRemoteRelayUrl(u) else { return nil }
        let subRaw = (d["relaySubUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = (subRaw != nil && Self.isAllowedRemoteRelayUrl(subRaw)) ? subRaw : nil
        let ver: Int64 = (d["relayVersion"] as? Int64)
            ?? (d["relayVersion"] as? Int).map(Int64.init)
            ?? (d["relayVersion"] as? Double).map(Int64.init)
            ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        return WatchPartyRelayInfo(
            relayUrl: u,
            relayStartOffset: (d["relayStartOffset"] as? Double) ?? 0,
            relayDuration: (d["relayDuration"] as? Double) ?? 0,
            relaySubUrl: sub,
            relayServer: (d["relayServer"] as? String) ?? Self.remoteHttpsRelay,
            relayVersion: ver,
            relayTitle: (d["relayTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Watch Party",
            relayEpId: (d["relayEpId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    private func mediaDict(_ m: WatchPartyMedia) -> [String: Any] {
        var d: [String: Any] = [
            "id": String(m.id.split(separator: ":").first ?? Substring(m.id)),
            "type": m.type,
            "name": m.name,
            "poster": m.poster ?? ""
        ]
        if let ep = m.episodeId, !ep.isEmpty { d["episodeId"] = ep }
        return d
    }

    private func parseMediaDict(_ d: [String: Any]?) -> WatchPartyMedia? {
        guard let d, let id = (d["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        let t = (d["type"] as? String) ?? "movie"
        let nm = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let po = (d["poster"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let ep = (d["episodeId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return WatchPartyMedia(id: id, type: t == "series" ? "series" : "movie", name: nm, poster: po, episodeId: ep)
    }

    private func publish(_ payload: [String: Any]) async {
        await publishToCode(roomCode, payload)
    }

    private func publishToCode(_ code: String, _ payload: [String: Any]) async {
        guard !code.isEmpty else { return }
        let topic = "\(topicPrefix)\(code.lowercased())"
        guard let url = URL(string: "\(relayBase)/\(topic)") else { return }
        var body = payload
        body["room"] = code
        body["senderId"] = clientId
        body["senderName"] = myDisplayName
        body["sentAt"] = Int64(Date().timeIntervalSince1970 * 1000.0)
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 8
        _ = try? await URLSession.shared.data(for: req)
    }

    private func handleIncoming(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = msg["op"] as? String,
              let msgRoom = msg["room"] as? String, msgRoom == roomCode,
              let senderId = msg["senderId"] as? String, senderId != clientId else { return }
        let senderName = (msg["senderName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Ami"
        let sentAtMs = (msg["sentAt"] as? Double) ?? (Date().timeIntervalSince1970 * 1000.0)
        let latencySec = max(0, min(8, (Date().timeIntervalSince1970 * 1000.0 - sentAtMs) / 1000.0))

        let msgHostId = (msg["hostId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? hostId
        upsertMember(id: senderId, name: senderName, isH: !msgHostId.isEmpty && senderId == msgHostId)

        switch op {
        case "hello":
            addChat(author: "", text: "\(senderName) a rejoint la Watch Party.", isSystem: true)
            lastToast = (UUID(), "👥 \(senderName) a rejoint la Watch Party")
            if isHost {
                sendStateHeartbeat(media: currentMedia, posSec: lastKnownHostPosSec, playing: lastKnownHostPlaying)
            }
        case "bye":
            members.removeAll { $0.id == senderId }
            addChat(author: "", text: "\(senderName) a quitté la salle.", isSystem: true)
        case "relay":
            if !msgHostId.isEmpty { hostId = msgHostId }
            if let ho = msg["hostOnly"] as? Bool { hostOnly = ho }
            if let m = parseMediaDict(msg["media"] as? [String: Any]) { currentMedia = m }
            if let r = parseRelayDict(msg["relay"] as? [String: Any]) {
                let changed = activeRelay?.relayVersion != r.relayVersion || activeRelay?.relayUrl != r.relayUrl
                activeRelay = r
                relayStatusText = "🛡️ Flux HTTPS sécurisé reçu (0 compte requis)"
                if changed {
                    addChat(author: "", text: "🛡️ Flux HTTPS distant reçu (\(r.relayTitle)).", isSystem: true)
                    pendingOpenRelay = r
                }
                let playing = (msg["playing"] as? Bool) ?? true
                let targetPos = ((msg["pos"] as? Double) ?? 0) + (playing ? latencySec : 0)
                remoteControl = WatchPartyRemoteControl(nonce: UUID(), action: "state", positionSec: targetPos, playing: playing, senderName: senderName, forceSeek: true)
            }
        case "state":
            if !msgHostId.isEmpty { hostId = msgHostId }
            if let ho = msg["hostOnly"] as? Bool { hostOnly = ho }
            if let m = parseMediaDict(msg["media"] as? [String: Any]) {
                currentMedia = m
            }
            if let r = parseRelayDict(msg["relay"] as? [String: Any]) {
                let changed = activeRelay?.relayVersion != r.relayVersion || activeRelay?.relayUrl != r.relayUrl
                activeRelay = r
                relayStatusText = "🛡️ Flux HTTPS sécurisé reçu (0 compte requis)"
                if changed { pendingOpenRelay = r }
            } else if let m = currentMedia, !isGuestMode {
                let k = "\(m.type):\(m.id):\(m.episodeId ?? "")"
                if k != lastAutoOpenedKey {
                    lastAutoOpenedKey = k
                    pendingOpenMedia = m
                }
            }
            let playing = (msg["playing"] as? Bool) ?? false
            let targetPos = ((msg["pos"] as? Double) ?? 0) + (playing ? latencySec : 0)
            remoteControl = WatchPartyRemoteControl(nonce: UUID(), action: "state", positionSec: targetPos, playing: playing, senderName: senderName, forceSeek: false)
        case "control":
            if hostOnly && senderId != hostId { return }
            let action = (msg["action"] as? String) ?? "seek"
            let playing = (msg["playing"] as? Bool) ?? false
            let targetPos = ((msg["pos"] as? Double) ?? 0) + (playing ? latencySec : 0)
            remoteControl = WatchPartyRemoteControl(nonce: UUID(), action: action, positionSec: targetPos, playing: playing, senderName: senderName, forceSeek: action == "seek")
            let actLbl = action == "pause" ? "a mis en pause" : (action == "play" ? "a relancé la lecture" : "a déplacé la lecture")
            lastToast = (UUID(), "👥 \(senderName) \(actLbl)")
        case "media":
            if let m = parseMediaDict(msg["media"] as? [String: Any]) {
                currentMedia = m
                lastAutoOpenedKey = "\(m.type):\(m.id):\(m.episodeId ?? "")"
                pendingOpenMedia = m
                addChat(author: "", text: "\(senderName) a lancé « \(m.name) ».", isSystem: true)
            }
        case "react":
            if let em = msg["emoji"] as? String, !em.isEmpty {
                floatingReaction = WatchPartyFloatingReaction(nonce: UUID(), emoji: em, author: senderName)
                addChat(author: senderName, text: em, isSystem: false)
            }
        case "chat":
            if let txt = msg["text"] as? String, !txt.isEmpty {
                addChat(author: senderName, text: txt, isSystem: false)
                lastToast = (UUID(), "💬 \(senderName) : \(String(txt.prefix(60)))")
            }
        case "hostOnly":
            if let ho = msg["hostOnly"] as? Bool {
                hostOnly = ho
                addChat(author: "", text: ho ? "🔒 Contrôle réservé à l'hôte." : "🔓 Tous les membres peuvent contrôler la lecture.", isSystem: true)
            }
        default:
            break
        }
    }

    private func upsertMember(id: String, name: String, isH: Bool) {
        let cutoff = Date().addingTimeInterval(-45)
        members.removeAll { $0.id != clientId && $0.lastSeen < cutoff }
        let entry = WatchPartyMember(id: id, name: name, isHost: isH, lastSeen: Date())
        if let idx = members.firstIndex(where: { $0.id == id }) {
            members[idx] = entry
        } else {
            members.append(entry)
        }
    }

    private func addChat(author: String, text: String, isSystem: Bool) {
        chatMessages.append(WatchPartyChatItem(author: author, text: text, isSystem: isSystem))
        if chatMessages.count > 60 { chatMessages.removeFirst() }
    }
}
