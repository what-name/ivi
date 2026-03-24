import ArgumentParser
import AppKit

struct Clipboard: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Clipboard access.",
        subcommands: [Get.self, Set.self, Copy.self]
    )
}

// MARK: - Helpers

private let imageExtensions: Swift.Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tiff", "bmp", "heic", "heif"]

private func formatBytes(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
    return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
}

// MARK: - Get

extension Clipboard {
    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Read clipboard contents. Detects text, images, and file URLs.")

        func run() throws {
            let pb = NSPasteboard.general
            guard let types = pb.types, !types.isEmpty else {
                throw ValidationError("Clipboard is empty.")
            }

            var found = false
            let hasFileURL = types.contains(.fileURL)

            // 1. File URLs (Finder copy)
            //    - Image files → read, convert to PNG, output IMAGE marker (auto-read into ivi context)
            //    - Other files → list paths as references
            if hasFileURL,
               let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                var imageURLs: [URL] = []
                var otherURLs: [URL] = []
                for url in urls {
                    if imageExtensions.contains(url.pathExtension.lowercased()) {
                        imageURLs.append(url)
                    } else {
                        otherURLs.append(url)
                    }
                }
                // Image files → read and output as IMAGE for vision
                for url in imageURLs {
                    if let image = NSImage(contentsOf: url),
                       let tiff = image.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let pngData = rep.representation(using: .png, properties: [:]) {
                        let w = rep.pixelsWide
                        let h = rep.pixelsHigh
                        let base64 = pngData.base64EncodedString()
                        print("IMAGE:image/png:\(w)x\(h):\(base64)")
                        found = true
                    }
                }
                // Non-image files → list paths
                if !otherURLs.isEmpty {
                    print("Files (\(otherURLs.count)):")
                    for url in otherURLs { print(url.path) }
                    found = true
                }
            }

            // 2. Image data on pasteboard (screenshot, browser "Copy Image") — no file URL.
            //    Must be first non-file output so IMAGE marker starts stdout for sidecar parsing.
            if !found, let imageType = pb.availableType(from: [.png, .tiff]) {
                if let data = pb.data(forType: imageType) {
                    let rep = NSBitmapImageRep(data: data)
                    let w = rep?.pixelsWide ?? 0
                    let h = rep?.pixelsHigh ?? 0

                    // Always convert to PNG — K2.5 doesn't support TIFF
                    let pngData: Data
                    if let r = rep, let converted = r.representation(using: .png, properties: [:]) {
                        pngData = converted
                    } else {
                        pngData = data
                    }

                    let base64 = pngData.base64EncodedString()
                    print("IMAGE:image/png:\(w)x\(h):\(base64)")
                    found = true
                }
            }

            // 3. Text — skip if we already have an image or files
            if !found, let string = pb.string(forType: .string) {
                let hasHTML = types.contains(.html)
                let label = hasHTML ? "Text (from rich text)" : "Text"
                let truncated = string.count > 10_000
                let content = truncated ? String(string.prefix(10_000)) : string
                print("\(label) (\(string.count) chars):\n\(content)\(truncated ? "\n(truncated)" : "")")
                found = true
            }

            if !found {
                let typeNames = types.map { $0.rawValue }.joined(separator: ", ")
                throw ValidationError("Clipboard contains unsupported content: \(typeNames)")
            }
        }
    }
}

// MARK: - Set (unchanged)

extension Clipboard {
    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set clipboard text contents.")

        @Argument(help: "Text to copy to clipboard.")
        var text: String

        func run() {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            print("Copied to clipboard.")
        }
    }
}

// MARK: - Copy (file → clipboard)

extension Clipboard {
    struct Copy: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Copy a file to clipboard. Images paste as image data; other files paste as file references.")

        @Argument(help: "Path to the file to copy.")
        var path: String

        func run() throws {
            let resolved = NSString(string: path).expandingTildeInPath
            let url = URL(fileURLWithPath: resolved)

            guard FileManager.default.fileExists(atPath: resolved) else {
                throw ValidationError("File not found: \(resolved)")
            }

            let ext = url.pathExtension.lowercased()
            let pb = NSPasteboard.general
            pb.clearContents()

            if imageExtensions.contains(ext) {
                // Image: write both image data (for paste into apps) and file URL (for Finder)
                guard let image = NSImage(contentsOf: url) else {
                    throw ValidationError("Could not read image: \(resolved)")
                }
                pb.writeObjects([image])
                // Also add file URL so Cmd+V works in Finder
                pb.writeObjects([url as NSURL])

                let w = Int(image.size.width)
                let h = Int(image.size.height)
                print("Copied image to clipboard (\(ext.uppercased()), \(w)x\(h)). Cmd+V to paste.")
            } else {
                // Any other file: write as file URL
                pb.writeObjects([url as NSURL])

                let attrs = try? FileManager.default.attributesOfItem(atPath: resolved)
                let size = attrs?[.size] as? Int ?? 0
                let name = url.lastPathComponent
                print("Copied file to clipboard: \(name) (\(formatBytes(size))). Cmd+V in Finder to paste.")
            }
        }
    }
}
