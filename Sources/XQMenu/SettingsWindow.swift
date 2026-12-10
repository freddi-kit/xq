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
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.identifier = identifier
            w.title = "xq Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 560, height: 640))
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
        rows = ConfigKeys.rows(Store.config())
        unknown = ConfigKeys.unknown(Store.rawConfig())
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
        .frame(minWidth: 460, idealWidth: 560, minHeight: rendering ? nil : 320)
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

    private var sections: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(ConfigKeys.groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(group, count: nil, tint: Tint.builds)
                    ForEach(model.rows.filter { $0.key.group == group }) { row($0) }
                }
            }
            if !model.unknown.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Not known to xq", count: model.unknown.count, tint: Tint.bad)
                    ForEach(model.unknown, id: \.name) { u in
                        HStack(alignment: .firstTextBaseline) {
                            Text(u.name).font(.callout.monospaced().weight(.medium))
                            Spacer(minLength: 12)
                            Text(u.value).font(.callout.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    Text("A typo, or a key of another version of xq: it is ignored.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ r: ConfigKeys.Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if r.changed {
                    Circle().fill(Tint.waiting).frame(width: 6, height: 6)
                }
                Text(r.key.name).font(.callout.monospaced().weight(.medium))
                Spacer(minLength: 12)
                Text(r.value).font(r.automatic ? .callout : .callout.monospaced().weight(r.changed ? .semibold : .regular))
                    .foregroundStyle(r.changed ? Tint.waiting : r.automatic ? .secondary : .primary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            Text(r.key.meaning).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if r.changed {
                Text("Default: \(r.key.defaultText)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
