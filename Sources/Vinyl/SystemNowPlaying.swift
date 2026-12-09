import Foundation

/// Reads the system-wide Now Playing session (the one shown in Control Center), so any
/// app that publishes media info works: YouTube Music or YouTube in Chrome/Safari/Arc,
/// Spotify, Apple Music, Tidal, podcasts, VLC…
///
/// macOS 15.4+ only answers MediaRemote queries from Apple-signed processes, so the
/// bundled helper library runs inside /usr/bin/perl and streams JSON lines back.
@MainActor
final class SystemNowPlayingBridge {
    struct Update {
        var active: Bool
        var playing: Bool
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var elapsed: Double?
        var rate: Double
        var pid: Int
        var itemID: String?
        var bundleID: String?
        var processBundleID: String?
        var appName: String?
        var artwork: Data?
    }

    enum Command: Int {
        case togglePlayPause = 2
        case nextTrack = 4
        case previousTrack = 5
        case seek = 24
    }

    var onUpdate: ((Update) -> Void)?
    /// Called when the helper stops working for good, so callers can fall back.
    var onUnavailable: (() -> Void)?

    /// True once the helper has delivered a valid message.
    private(set) var isHealthy = false
    private(set) var isUnavailable = false

    private var process: Process?
    private var stdinPipe: Pipe?
    private var buffer = Data()
    private var failures = 0
    private var shouldRun = false

    private var libraryURL: URL? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("libVinylNowPlaying.dylib")
    }

    private var scriptURL: URL? {
        Bundle.main.url(forResource: "run-adapter", withExtension: "pl")
    }

    private var helperFilesExist: Bool {
        guard let libraryURL, let scriptURL else { return false }
        return FileManager.default.fileExists(atPath: libraryURL.path) && FileManager.default.fileExists(atPath: scriptURL.path)
    }

    func start() {
        shouldRun = true
        guard process == nil, !isUnavailable else { return }
        guard helperFilesExist, let libraryURL, let scriptURL else {
            markUnavailable()
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, libraryURL.path, "vinyl_stream"]
        let output = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        process.standardError = FileHandle.nullDevice

        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let process, self.process === process else { return }
                    self.consume(data)
                }
            }
        }
        process.terminationHandler = { [weak self] exited in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.process === exited else { return }
                    self.didTerminate()
                }
            }
        }

        do {
            try process.run()
            self.process = process
            self.stdinPipe = input
        } catch {
            didTerminate()
        }
    }

    func stop() {
        shouldRun = false
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        stdinPipe = nil
        buffer.removeAll()
        isHealthy = false
    }

    func send(_ command: Command, in update: Update, position: Double? = nil) {
        guard isHealthy, update.active, update.pid > 0 else { return }
        var environment = [
            "VINYL_COMMAND": String(command.rawValue),
            "VINYL_PID": String(update.pid),
            "VINYL_TITLE": update.title,
        ]
        if let position, position.isFinite { environment["VINYL_POSITION"] = String(position) }
        environment["VINYL_ITEM"] = update.itemID
        environment["VINYL_PROCESS_BUNDLE"] = update.processBundleID
        send(environment: environment)
    }

    private func send(environment: [String: String]) {
        guard helperFilesExist, let libraryURL, let scriptURL else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, libraryURL.path, "vinyl_send"]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private func didTerminate() {
        process = nil
        stdinPipe = nil
        buffer.removeAll()
        isHealthy = false
        failures += 1
        guard failures < 6 else {
            markUnavailable()
            return
        }
        let delay = Double(failures) * 2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shouldRun else { return }
                self.start()
            }
        }
    }

    private func markUnavailable() {
        isHealthy = false
        isUnavailable = true
        onUnavailable?()
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if json["error"] != nil {
                stop()
                markUnavailable()
                return
            }
            isHealthy = true
            failures = 0
            onUpdate?(Self.parse(json))
        }
    }

    private static func parse(_ json: [String: Any]) -> Update {
        func string(_ key: String) -> String { (json[key] as? String) ?? "" }
        func number(_ key: String) -> Double { (json[key] as? NSNumber)?.doubleValue ?? 0 }
        return Update(
            active: (json["active"] as? NSNumber)?.boolValue ?? false,
            playing: (json["playing"] as? NSNumber)?.boolValue ?? false,
            title: string("title"),
            artist: string("artist"),
            album: string("album"),
            duration: number("duration"),
            elapsed: (json["elapsed"] as? NSNumber)?.doubleValue,
            rate: number("rate"),
            pid: (json["pid"] as? NSNumber)?.intValue ?? 0,
            itemID: json["id"] as? String,
            bundleID: json["bundleID"] as? String,
            processBundleID: json["processBundleID"] as? String,
            appName: json["appName"] as? String,
            artwork: (json["artwork"] as? String).flatMap { Data(base64Encoded: $0) }
        )
    }
}
