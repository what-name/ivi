import ArgumentParser
import Foundation
import MediaRemoteAdapter

struct Spotify: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Spotify search and playback.",
        subcommands: [Search.self, Play.self]
    )
}

// MARK: - Helpers

/// Synchronous HTTP request helper (ivi-system is a short-lived CLI).
private func httpRequest(_ request: URLRequest) throws -> (status: Int, data: Data) {
    let semaphore = DispatchSemaphore(value: 0)
    var responseData: Data?
    var responseError: Error?
    var statusCode = 0
    let task = URLSession.shared.dataTask(with: request) { data, response, error in
        responseData = data
        responseError = error
        statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        semaphore.signal()
    }
    task.resume()
    if semaphore.wait(timeout: .now() + 15) == .timedOut {
        task.cancel()
        throw ExitError("Spotify request timed out (\(request.url?.host ?? "")).")
    }
    if let error = responseError {
        throw ExitError("Spotify request failed: \(error.localizedDescription)")
    }
    return (statusCode, responseData ?? Data())
}

/// Search the Spotify catalog with the Client Credentials flow.
/// Needs SPOTIFY_CLIENT_ID + SPOTIFY_CLIENT_SECRET (sidecar/.env) from a free
/// Spotify developer app. Playback itself doesn't need them.
private func spotifySearch(query: String, type: String, limit: Int) throws -> [[String: Any]] {
    let env = ProcessInfo.processInfo.environment
    guard let clientId = env["SPOTIFY_CLIENT_ID"], !clientId.isEmpty,
          let clientSecret = env["SPOTIFY_CLIENT_SECRET"], !clientSecret.isEmpty else {
        throw ExitError("Spotify search needs SPOTIFY_CLIENT_ID and SPOTIFY_CLIENT_SECRET in sidecar/.env (free app at developer.spotify.com). Playing a known spotify: URI still works without them.")
    }

    // 1. Access token
    var tokenRequest = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
    tokenRequest.httpMethod = "POST"
    let basic = Data("\(clientId):\(clientSecret)".utf8).base64EncodedString()
    tokenRequest.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
    tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    tokenRequest.httpBody = Data("grant_type=client_credentials".utf8)
    tokenRequest.timeoutInterval = 10
    let token = try httpRequest(tokenRequest)
    guard token.status == 200,
          let tokenJson = try? JSONSerialization.jsonObject(with: token.data) as? [String: Any],
          let accessToken = tokenJson["access_token"] as? String else {
        let body = String(data: token.data, encoding: .utf8) ?? ""
        throw ExitError("Spotify auth failed (\(token.status)): \(body)")
    }

    // 2. Catalog search — market is required with Client Credentials (no user context)
    var components = URLComponents(string: "https://api.spotify.com/v1/search")!
    components.queryItems = [
        URLQueryItem(name: "q", value: query),
        URLQueryItem(name: "type", value: type),
        URLQueryItem(name: "limit", value: String(limit)),
        URLQueryItem(name: "market", value: "US"),
    ]
    var searchRequest = URLRequest(url: components.url!)
    searchRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    searchRequest.timeoutInterval = 10
    let search = try httpRequest(searchRequest)
    guard search.status == 200,
          let json = try? JSONSerialization.jsonObject(with: search.data) as? [String: Any] else {
        let body = String(data: search.data, encoding: .utf8) ?? ""
        throw ExitError("Spotify search failed (\(search.status)): \(body)")
    }

    // 3. Flatten to what ivi needs
    var results: [[String: Any]] = []
    for (_, section) in json {
        guard let items = (section as? [String: Any])?["items"] as? [Any] else { continue }
        for case let item as [String: Any] in items {
            var entry: [String: Any] = [:]
            if let v = item["name"] as? String { entry["name"] = v }
            if let v = item["uri"] as? String { entry["uri"] = v }
            if let v = item["type"] as? String { entry["type"] = v }
            if let artists = item["artists"] as? [[String: Any]] {
                entry["artist"] = artists.map { ($0["name"] as? String) ?? "Unknown" }.joined(separator: ", ")
            }
            if let album = item["album"] as? [String: Any], let v = album["name"] as? String { entry["album"] = v }
            if let owner = item["owner"] as? [String: Any], let v = owner["display_name"] as? String { entry["owner"] = v }
            if let show = item["show"] as? [String: Any] {
                if let v = show["name"] as? String { entry["show"] = v }
                if let v = show["publisher"] as? String { entry["publisher"] = v }
            }
            if let ms = item["duration_ms"] as? Int { entry["duration"] = Int((Double(ms) / 1000).rounded()) }
            results.append(entry)
        }
    }
    return results
}

/// Check if Spotify.app is running.
private func isSpotifyRunning() -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    proc.arguments = ["-x", "Spotify"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
    return proc.terminationStatus == 0
}

/// Launch Spotify and wait for it to be ready.
private func ensureSpotifyRunning() {
    guard !isSpotifyRunning() else { return }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-a", "Spotify"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()

    // Poll until running (up to 5s)
    for _ in 0..<10 {
        usleep(500_000)
        if isSpotifyRunning() {
            // Extra wait for Spotify to initialize
            usleep(1_000_000)
            return
        }
    }
}

/// Play a URI via AppleScript.
private func appleScriptPlay(uri: String) -> Bool {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = ["-e", "tell application \"Spotify\" to play track \"\(uri)\""]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
    return proc.terminationStatus == 0
}

/// Poll media info until the expected URI is playing or timeout. Returns JSON string.
/// Checks that the track actually changed (not just that something was already playing).
private func waitForPlayback(paths: (script: String, lib: String), uri: String, maxAttempts: Int = 10) -> String {
    // Snapshot current state before waiting
    let before = getMediaState(paths: paths)
    let prevTitle = before?["title"] as? String
    let wasPlaying = before?["playing"] as? Bool ?? false

    // Determine what kind of change to look for
    let isTrack = uri.hasPrefix("spotify:track:") || uri.hasPrefix("spotify:episode:")

    for _ in 0..<maxAttempts {
        usleep(500_000)
        guard let info = getMediaState(paths: paths), info["playing"] as? Bool == true else { continue }

        let currentTitle = info["title"] as? String

        if isTrack {
            // For track/episode URIs: wait until the title changes (new track loaded)
            if !wasPlaying || currentTitle != prevTitle {
                var result = info
                result["ok"] = true
                return jsonString(result)
            }
        } else {
            // For album/playlist/artist: just confirm something is playing
            // (we can't easily predict the first track title)
            if !wasPlaying || currentTitle != prevTitle {
                var result = info
                result["ok"] = true
                return jsonString(result)
            }
        }
    }
    // Timeout
    if let info = getMediaState(paths: paths) {
        var result = info
        result["ok"] = false
        return jsonString(result)
    }
    return "{\"ok\":false,\"error\":\"Playback did not start\"}"
}

/// Get current media state via Perl bridge.
private func getMediaState(paths: (script: String, lib: String)) -> [String: Any]? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    proc.arguments = [paths.script, paths.lib, "get"]

    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    do {
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty, output != "NIL",
              let jsonData = output.data(using: .utf8),
              let trackInfo = try? JSONDecoder().decode(TrackInfo.self, from: jsonData) else {
            return nil
        }

        let p = trackInfo.payload
        var dict: [String: Any] = [
            "title": p.title ?? "Unknown",
            "artist": p.artist ?? "Unknown",
            "app": p.applicationName ?? "Unknown",
            "playing": p.isPlaying ?? false,
            "elapsed": Int(p.currentElapsedTime ?? 0),
            "duration": Int((p.durationMicros ?? 0) / 1_000_000),
        ]
        if let album = p.album, !album.isEmpty {
            dict["album"] = album
        }
        return dict
    } catch {
        return nil
    }
}

/// Convert dict to compact JSON string.
private func jsonString(_ dict: [String: Any]) -> String {
    // Ordered keys for consistent output
    let keys = ["ok", "title", "artist", "album", "app", "playing", "elapsed", "duration", "error"]
    var parts: [String] = []
    for key in keys {
        guard let value = dict[key] else { continue }
        switch value {
        case let b as Bool:
            parts.append("\"\(key)\":\(b)")
        case let i as Int:
            parts.append("\"\(key)\":\(i)")
        case let s as String:
            parts.append("\"\(key)\":\"\(jsonEscapeSpotify(s))\"")
        default:
            parts.append("\"\(key)\":\"\(value)\"")
        }
    }
    return "{\(parts.joined(separator: ","))}"
}

private func jsonEscapeSpotify(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
     .replacingOccurrences(of: "\"", with: "\\\"")
     .replacingOccurrences(of: "\n", with: "\\n")
}

// MARK: - Subcommands

extension Spotify {

    struct Search: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Search Spotify catalog.")

        @Argument(help: "Search query.")
        var query: String

        @Option(name: .long, help: "Type: track (default), album, artist, playlist, show, episode")
        var type: String = "track"

        @Option(name: .long, help: "Max results (1-10).")
        var limit: Int = 5

        mutating func run() throws {
            let results = try spotifySearch(query: query, type: type, limit: min(limit, 10))

            if results.isEmpty {
                throw ExitError("No results found on Spotify.")
            }

            for (i, r) in results.enumerated() {
                let name = r["name"] as? String ?? "Unknown"
                let uri = r["uri"] as? String ?? ""
                var parts = ["\(i + 1). \"\(name)\""]
                if let artist = r["artist"] as? String { parts.append("by \(artist)") }
                if let album = r["album"] as? String { parts.append("(\(album))") }
                if let show = r["show"] as? String { parts.append("[\(show)]") }
                if let publisher = r["publisher"] as? String { parts.append("by \(publisher)") }
                if let owner = r["owner"] as? String { parts.append("by \(owner)") }
                if let duration = r["duration"] as? Int {
                    let m = duration / 60
                    let s = duration % 60
                    parts.append("[\(m):\(String(format: "%02d", s))]")
                }
                print("\(parts.joined(separator: " "))\n   URI: \(uri)")
            }
        }
    }

    struct Play: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Play a Spotify URI.")

        @Argument(help: "Spotify URI (spotify:track:xxx, spotify:album:xxx, etc.)")
        var uri: String

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }

            // Only track URIs reliably auto-play from cold start
            let isTrack = uri.hasPrefix("spotify:track:")
            if !isTrack {
                ensureSpotifyRunning()
            }

            guard appleScriptPlay(uri: uri) else {
                throw ExitError("AppleScript play failed.")
            }

            // Poll until playback confirmed or timeout
            print(waitForPlayback(paths: paths, uri: uri))
        }
    }
}
