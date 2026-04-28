import ArgumentParser

@main
struct IviSystem: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ivi-system",
        abstract: "Native Mac control for ivi.",
        subcommands: [Audio.self, Clipboard.self, Display.self, Media.self, Spotify.self, SystemInfo.self, Window.self]
    )
}
