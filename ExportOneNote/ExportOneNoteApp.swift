import SwiftUI

@main
struct ExportOneNoteApp: App {
    @StateObject private var state = AppState()

    init() {
        // Mode ligne de commande (tests, automatisation) : voir CommandLine.swift.
        if let status = CommandLineMode.runIfRequested() {
            exit(status)
        }
    }

    var body: some Scene {
        Window("Export OneNote → Markdown", id: "main") {
            ContentView(state: state)
        }
        .defaultSize(width: 940, height: 640)
    }
}
