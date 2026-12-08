import ArgumentParser
import Foundation
import MediaRemoteAdapter

struct Media: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Media playback control.",
        subcommands: [Info.self, Play.self, Pause.self, Next.self, Previous.self, Seek.self]
    )
}

// MARK: - Helpers

/// Call the Perl bridge directly. We bypass MediaController's async dispatch
/// because it uses DispatchQueue.main callbacks which deadlock in a CLI.
@discardableResult
private func runPerlDirect(script: String, lib: String, command: String, args: [String]) -> (output: String, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    process.arguments = [script, lib, command] + args

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice

    do {
        try process.run()
        // Read stdout BEFORE waitUntilExit to avoid pipe buffer deadlock
        // (artwork base64 can be >200KB, pipe buffer is ~64KB)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (output, process.terminationStatus)
    } catch {
        return ("Error: \(error.localizedDescription)", -1)
    }
}

/// Find Perl script and dylib paths relative to our executable.
func findPerlPaths() -> (script: String, lib: String)? {
    let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let execDir = execURL.deletingLastPathComponent()

    // Newer SwiftPM toolchains put bundle resources under Contents/Resources;
    // older ones put them at the bundle root. Accept both.
    let bundle = execDir.appendingPathComponent("MediaRemoteAdapter_MediaRemoteAdapter.bundle")
    let candidates = [
        bundle.appendingPathComponent("Contents/Resources/run.pl").path,
        bundle.appendingPathComponent("run.pl").path,
    ]
    let lib = execDir.appendingPathComponent("libMediaRemoteAdapter.dylib").path

    guard let script = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }),
          FileManager.default.fileExists(atPath: lib) else {
        return nil
    }

    return (script, lib)
}

/// Format seconds as m:ss.
private func formatTime(_ totalSeconds: Int) -> String {
    let m = totalSeconds / 60
    let s = totalSeconds % 60
    return "\(m):\(String(format: "%02d", s))"
}

/// Send a command, wait for state to propagate, then fetch and print now-playing JSON.
/// Track changes (next/previous) need longer for the app to load new metadata.
/// expectedPlaying: what `playing` should be after the command (nil = don't check).
private func execAndPrint(paths: (script: String, lib: String), command: String, args: [String] = [], delayMs: UInt32 = 300, expectedPlaying: Bool? = nil) {
    runPerlDirect(script: paths.script, lib: paths.lib, command: command, args: args)
    usleep(delayMs * 1000)
    printNowPlaying(paths: paths, expectedPlaying: expectedPlaying)
}

/// Fetch now-playing state and print as JSON. Returns true if media was found.
/// If expectedPlaying is set, checks if the state matches and reports ok/FAILED.
@discardableResult
private func printNowPlaying(paths: (script: String, lib: String), expectedPlaying: Bool? = nil) -> Bool {
    let (output, status) = runPerlDirect(script: paths.script, lib: paths.lib, command: "get", args: [])

    guard status == 0, !output.isEmpty, output != "NIL",
          let jsonData = output.data(using: .utf8),
          let trackInfo = try? JSONDecoder().decode(TrackInfo.self, from: jsonData) else {
        return false
    }

    let p = trackInfo.payload
    let durationSec = Int((p.durationMicros ?? 0) / 1_000_000)
    let elapsedSec = Int(p.currentElapsedTime ?? 0)
    let isPlaying = p.isPlaying ?? false

    var parts: [String] = []

    // Check if the command actually worked
    if let expected = expectedPlaying {
        let ok = (isPlaying == expected)
        parts.append("\"ok\":\(ok)")
    }

    parts.append("\"title\":\"\(jsonEscape(p.title ?? "Unknown"))\"")
    parts.append("\"artist\":\"\(jsonEscape(p.artist ?? "Unknown"))\"")
    if let album = p.album, !album.isEmpty {
        parts.append("\"album\":\"\(jsonEscape(album))\"")
    }
    parts.append("\"app\":\"\(jsonEscape(p.applicationName ?? "Unknown"))\"")
    parts.append("\"playing\":\(isPlaying)")
    parts.append("\"elapsed\":\(elapsedSec)")
    parts.append("\"duration\":\(durationSec)")

    print("{\(parts.joined(separator: ","))}")
    return true
}

/// Escape a string for JSON output.
private func jsonEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
     .replacingOccurrences(of: "\"", with: "\\\"")
     .replacingOccurrences(of: "\n", with: "\\n")
     .replacingOccurrences(of: "\r", with: "\\r")
     .replacingOccurrences(of: "\t", with: "\\t")
}

// MARK: - Subcommands

extension Media {

    struct Info: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Get now-playing info.")

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            if !printNowPlaying(paths: paths) {
                throw ExitError("No media playing.")
            }
        }
    }

    struct Play: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resume playback.")

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            execAndPrint(paths: paths, command: "play", expectedPlaying: true)
        }
    }

    struct Pause: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Pause playback.")

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            execAndPrint(paths: paths, command: "pause", expectedPlaying: false)
        }
    }

    struct Next: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Next track.")

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            execAndPrint(paths: paths, command: "next_track", delayMs: 500)
        }
    }

    struct Previous: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Previous track.")

        mutating func run() throws {
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            execAndPrint(paths: paths, command: "previous_track", delayMs: 500)
        }
    }

    struct Seek: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Seek to position in seconds.")

        @Argument(help: "Position in seconds.")
        var seconds: Double

        mutating func run() throws {
            guard seconds >= 0 else {
                throw ExitError("Seconds must be >= 0.")
            }
            guard let paths = findPerlPaths() else {
                throw ExitError("MediaRemote bridge not found.")
            }
            execAndPrint(paths: paths, command: "set_time", args: [String(seconds)])
        }
    }
}
