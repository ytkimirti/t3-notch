import Foundation

struct Config: Decodable {
    struct Server: Decodable {
        let url: String   // e.g. http://my-server.my-tailnet.ts.net:3773 (ATS allows plain HTTP to ts.net, IPs, and local hosts)
        let token: String // `t3 auth session issue --scope orchestration:read --token-only`
    }
    /// One server: `url` and `token` at the top level. Several: `servers`. Both: all of them.
    let url: String?
    let token: String?
    private let servers: [Server]?
    let style: String?   // "critters" (default) or "equalizer"
    let traits: Bool?    // easter-egg traits on critters, off by default

    /// Every configured server, each URL once.
    var allServers: [Server] {
        var all: [Server] = []
        if let url, let token { all.append(Server(url: url, token: token)) }
        var seen = Set<String>()
        return (all + (servers ?? [])).filter { seen.insert($0.url.trimmingCharacters(in: ["/"]).lowercased()).inserted }
    }

    var wingStyle: WingStyle {
        guard let style else { return .critters }
        if let s = WingStyle(rawValue: style) { return s }
        log("unknown style \"\(style)\", using critters")
        return .critters
    }

    static let path = NSString(string: "~/.config/t3-notch/config.json").expandingTildeInPath

    static func load() throws -> Config {
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        if (config.url == nil) != (config.token == nil) { throw ConfigError.halfServer }
        if config.allServers.isEmpty { throw ConfigError.noServers }
        return config
    }

    enum ConfigError: Error, CustomStringConvertible {
        case noServers, halfServer
        var description: String {
            switch self {
            case .noServers: "no server: set \"url\" and \"token\", or \"servers\": [{\"url\", \"token\"}]"
            case .halfServer: "top-level \"url\" and \"token\" go together"
            }
        }
    }
}

/// Subscribes to T3's `orchestration.subscribeShell` over the Effect RPC WebSocket at `/ws`.
/// The server pushes one snapshot, then a `thread.updated` per change, so nothing polls.
@MainActor
final class T3Client {
    private let config: Config.Server
    private let source: Int
    private let store: Store
    private let session = URLSession(configuration: .ephemeral)
    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var backoff: TimeInterval = 1
    private var lastPong = Date()
    private var fetchingEnvironment = false

    init(server: Config.Server, source: Int, store: Store) {
        config = server
        self.source = source
        self.store = store
    }

    func start() {
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.heartbeat() }
        }
        connect()
    }

    /// Drops the socket and dials again right away (wake from sleep).
    func reconnectNow() {
        backoff = 1
        connect()
    }

    private func connect() {
        generation += 1
        let gen = generation
        task?.cancel(with: .goingAway, reason: nil)
        store.setConnected(source, false)

        guard var comps = URLComponents(string: config.url) else { return }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: "2")]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 64 << 20
        self.task = task
        task.resume()
        lastPong = Date()
        send(task, [
            "_tag": "Request", "id": "1", "tag": "orchestration.subscribeShell",
            "payload": ["omitIdleSubagents": true, "omitOlderSettled": true], "headers": [],
        ])
        Task { await receiveLoop(task, gen: gen) }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask, gen: Int) async {
        var firstSnapshot = true
        while gen == generation {
            let message: URLSessionWebSocketTask.Message
            do { message = try await task.receive() } catch {
                if gen == generation { log("\(config.url): receive failed: \(error.localizedDescription)") }
                break
            }
            // A socket we already replaced can still deliver a message; drop it.
            guard gen == generation else { return }
            let data: Data
            switch message {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: data) else { continue }
            let messages = (parsed as? [[String: Any]]) ?? [parsed as? [String: Any] ?? [:]]
            for m in messages {
                switch m["_tag"] as? String {
                case "Chunk":
                    store.setConnected(source, true)
                    backoff = 1
                    if store.environments[source] == nil { Task { await fetchEnvironmentId() } }
                    for v in m["values"] as? [[String: Any]] ?? [] { store.apply(v, firstSnapshot: &firstSnapshot, source: source) }
                    send(task, ["_tag": "Ack", "requestId": m["requestId"] ?? "1"])
                case "Pong":
                    lastPong = Date()
                case "Ping":
                    send(task, ["_tag": "Pong"])
                case "Exit", "Defect", "ClientProtocolError":
                    log("\(config.url): stream ended: \(String(data: data.prefix(300), encoding: .utf8) ?? "")")
                    task.cancel(with: .goingAway, reason: nil)
                default:
                    break
                }
            }
        }
        guard gen == generation else { return }
        store.setConnected(source, false)
        let delay = backoff
        backoff = min(backoff * 2, 30)
        try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
        if gen == generation { connect() }
    }

    private func heartbeat() {
        if Date().timeIntervalSince(lastPong) > 50 {
            log("\(config.url): no pong for 50s, reconnecting")
            reconnectNow()
            return
        }
        if let task { send(task, ["_tag": "Ping"]) }
    }

    private func send(_ task: URLSessionWebSocketTask, _ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    private func fetchEnvironmentId() async {
        guard store.environments[source] == nil, !fetchingEnvironment,
              let url = URL(string: config.url + "/.well-known/t3/environment") else { return }
        fetchingEnvironment = true
        defer { fetchingEnvironment = false }
        do {
            let (data, _) = try await session.data(from: url)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            store.environments[source] = json?["environmentId"] as? String
        } catch {
            log("\(config.url): environment lookup failed: \(error.localizedDescription)")
        }
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[t3notch] \(message)\n".utf8))
}
