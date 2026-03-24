import ArgumentParser

@main
struct IviSystem: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ivi-system",
        abstract: "Native Mac control for ivi.",
        subcommands: [Audio.self, Display.self, SystemInfo.self]
    )
}
