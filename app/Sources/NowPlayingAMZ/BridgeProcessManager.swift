import Foundation

/// Launches and manages the local Node.js Alexa bridge child process.
final class BridgeProcessManager {
    let port: Int
    private var process: Process?
    private var stderrPipe: Pipe?
    private(set) var lastError: String?

    init(port: Int = 48731) {
        self.port = port
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    /// Starts the bridge unless one is already running on the configured port.
    func startIfNeeded() async -> Bool {
        if await isBridgeReachable() {
            return true
        }

        guard let nodePath = findNodeBinary() else {
            lastError = "Node.js not found. Install Node.js (e.g. via Homebrew: brew install node)."
            return false
        }

        guard let serverScript = findBridgeServerScript() else {
            lastError = "Could not locate bridge/server.mjs."
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [serverScript.path]
        proc.currentDirectoryURL = serverScript.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["PORT"] = String(port)
        // Ensure Homebrew / common paths are visible
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "")
        proc.environment = env

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        self.stderrPipe = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    self?.lastError = trimmed
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
        } catch {
            lastError = "Failed to start bridge: \(error.localizedDescription)"
            return false
        }

        // Wait up to 6 seconds for /health to respond
        for _ in 0..<30 {
            if await isBridgeReachable() {
                lastError = nil
                return true
            }
            if !proc.isRunning {
                break
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        if lastError == nil {
            lastError = "Bridge did not become ready in time."
        }
        return false
    }

    func stop() {
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        stderrPipe = nil
    }

    private func isBridgeReachable() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("health"))
        req.timeoutInterval = 1.0
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                return true
            }
        } catch {
            return false
        }
        return false
    }

    private func findNodeBinary() -> String? {
        let fm = FileManager.default
        if let envNode = ProcessInfo.processInfo.environment["NOW_PLAYING_AMZ_NODE"],
           fm.isExecutableFile(atPath: envNode) {
            return envNode
        }

        // 1. Prefer the Node.js binary bundled inside the .app
        if let resourceURL = Bundle.main.resourceURL {
            let bundledNode = resourceURL
                .appendingPathComponent("node")
                .appendingPathComponent("node")
                .path
            if fm.isExecutableFile(atPath: bundledNode) {
                return bundledNode
            }
        }

        // 2. Fallback to system-installed Node.js (useful during `swift run`)
        let candidates = [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }

        // Fallback: ask login shell `which node`
        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        which.arguments = ["which", "node"]
        let pipe = Pipe()
        which.standardOutput = pipe
        which.standardError = FileHandle.nullDevice
        if (try? which.run()) != nil {
            which.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let path = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty,
               fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func findBridgeServerScript() -> URL? {
        let fm = FileManager.default

        // 1. Explicit override via environment variable
        if let dir = ProcessInfo.processInfo.environment["NOW_PLAYING_AMZ_BRIDGE_DIR"] {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("server.mjs")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // 2. Bundled inside NowPlayingAMZ.app/Contents/Resources/bridge/server.mjs
        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL
                .appendingPathComponent("bridge")
                .appendingPathComponent("server.mjs")
            if fm.fileExists(atPath: bundled.path) {
                return bundled
            }
        }

        // 3. Walk up from the executable path (works when running `swift run` in repo)
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        var cursor = exeURL.deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = cursor
                .appendingPathComponent("bridge")
                .appendingPathComponent("server.mjs")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }

        // 4. Relative to current working directory
        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("bridge")
            .appendingPathComponent("server.mjs")
        if fm.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }

        return nil
    }
}
