import AppKit
import SwiftUI
import XQCore

// MARK: - Window

/// The Settings window: every config key with its value in the config in use, its default and its meaning. Read only:
/// the values are changed in the config file (Open opens it), and the window follows the file as it changes.
/// Made with AppKit on demand, so that nothing opens when the menu bar app starts
@MainActor
enum SettingsWindow {
    static let identifier = NSUserInterfaceItemIdentifier("xq-settings")
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView())
            // The window keeps the size it is given (the table scrolls inside it) instead of growing to the table's height
            host.sizingOptions = []
            let w = NSWindow(contentViewController: host)
            w.identifier = identifier
            w.title = "xq Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            // Never taller than the screen below the menu bar
            let room = NSScreen.main?.visibleFrame.height ?? 800
            w.setContentSize(NSSize(width: 860, height: min(680, room - 60)))
            w.contentMinSize = NSSize(width: 720, height: 320)
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Whether a window is the Settings window (the menu's open and close follow only its own window)
    static func owns(_ object: Any?) -> Bool { (object as? NSWindow)?.identifier == identifier }
}

// MARK: - Contents

@MainActor @Observable
final class SettingsModel {
    var configName = ""
    var configPath = ""
    var source = ""
    var projectPath: String?
    var rows: [ConfigKeys.Row] = []
    var unknown: [(name: String, value: String)] = []

    init() { reload() }

    func reload() {
        let active = Store.activeConfig
        configName = active.name
        configPath = (Store.configURL.path as NSString).abbreviatingWithTildeInPath
        source = active.source
        projectPath = Settings.current.projectConfigURL.map { ($0.path as NSString).abbreviatingWithTildeInPath }
        let raw = Store.rawConfig()
        rows = ConfigKeys.rows(Store.config(), raw: raw)
        unknown = ConfigKeys.unknown(raw)
    }

    func open() {
        let url = Store.configURL
        // A .json file may have no app to open it: then show it in the Finder
        if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func reveal() { NSWorkspace.shared.activateFileViewerSelecting([Store.configURL]) }
}

struct SettingsView: View {
    @SwiftUI.State private var model = SettingsModel()
    /// Rendering to an image (xq-menu --render-settings): drawn whole, without scrolling or reloading
    var rendering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if rendering {
                sections
            } else {
                ScrollView(.vertical) { sections }
            }
            Divider()
            Text("Read only. Change the values in the file: xq reads it each time.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(minWidth: 720, idealWidth: 860, minHeight: rendering ? nil : 320)
        // Follows the file while the window is open
        .task {
            guard !rendering else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                model.reload()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Config").font(.headline)
                    Text(model.configName).font(.headline.monospaced()).foregroundStyle(Tint.running)
                }
                Text(model.configPath).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                // Which config is in use comes from XQ_CONFIG or xq config use; nothing to say for the default one
                if model.source != "default" {
                    Text("In use: \(model.source)").font(.caption).foregroundStyle(.secondary)
                }
                if let p = model.projectPath {
                    Text("Project keys from \(p)").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button("Open") { model.open() }.buttonStyle(PillButtonStyle(tint: Tint.running))
            Button("Finder") { model.reveal() }.buttonStyle(PillButtonStyle())
        }
        .padding(16)
    }

    /// One table: Key, Value, Default and Meaning, with a heading row for each group. A Grid rather than a Table, so
    /// that it can also be rendered to an image (an AppKit table cannot)
    private var sections: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 0) {
            GridRow {
                ForEach(["Key", "Value", "Default", "Meaning"], id: \.self) { title in
                    Text(title.uppercased()).font(.caption2.weight(.bold)).tracking(0.6).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 6)
            Divider()
            ForEach(ConfigKeys.groups, id: \.self) { group in
                GridRow {
                    Text(group.uppercased()).font(.caption2.weight(.bold)).tracking(0.6).foregroundStyle(Tint.builds)
                        .gridCellColumns(4)
                }
                .padding(.top, 14).padding(.bottom, 4)
                ForEach(model.rows.filter { $0.key.group == group }) { r in
                    row(r)
                    Divider().opacity(0.6)
                }
            }
            if !model.unknown.isEmpty {
                GridRow {
                    Text("NOT KNOWN TO XQ").font(.caption2.weight(.bold)).tracking(0.6).foregroundStyle(Tint.bad)
                        .gridCellColumns(4)
                }
                .padding(.top, 14).padding(.bottom, 4)
                ForEach(model.unknown, id: \.name) { u in
                    GridRow {
                        Text(u.name).font(.callout.monospaced().weight(.medium)).foregroundStyle(Tint.bad)
                        Text(u.value).font(.callout.monospaced()).foregroundStyle(.secondary)
                        Text("")
                        meaning("A typo, or a key of another version of xq: it is ignored")
                    }
                    .padding(.vertical, 6)
                    Divider().opacity(0.6)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ r: ConfigKeys.Row) -> some View {
        GridRow {
            HStack(spacing: 5) {
                Circle().fill(r.changed ? Tint.waiting : .clear).frame(width: 6, height: 6)
                Text(r.key.name).font(.callout.monospaced().weight(.medium))
            }
            .fixedSize()
            Text(r.value)
                .font(r.automatic ? .callout : .callout.monospaced().weight(r.changed ? .semibold : .regular))
                .foregroundStyle(r.changed ? Tint.waiting : r.automatic ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: 180, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(r.key.defaultText)
                .font(ConfigKeys.isJSON(r.key.defaultText) ? .caption.monospaced() : .caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 120, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            meaning(r.key.meaning)
        }
        .padding(.vertical, 6)
    }

    private func meaning(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
