import AppKit
import SwiftUI
import XQCore

// Shows xq status in the menu bar. Same content as `xq status` (reads ~/Library/Application Support/xq/).
//
// Kept light on purpose: while the menu is closed only the icon needs data, so it refreshes rarely and skips the CPU
// measurement and the policy script. Running times count up by themselves (Text timer styles), so nothing redraws every
// second.

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Stay out of the Dock (menu bar only)
        NSApp.setActivationPolicy(.accessory)
        // xq-menu --render image.png [--dark]: render the menu contents to an image and exit (for checking the look).
        // --render-settings renders the Settings window's contents instead
        let args = CommandLine.arguments
        let dark = args.contains("--dark")
        if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                await Self.render(to: url, dark: dark)
                exit(0)
            }
        } else if let i = args.firstIndex(of: "--render-settings"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                Self.write(SettingsView(rendering: true).frame(width: 860), to: url, dark: dark)
                exit(0)
            }
        }
    }

    /// Renders a view to a PNG file (twice the size, on the window background)
    @MainActor static func write(_ view: some View, to url: URL, dark: Bool) {
        let content = view
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let r = ImageRenderer(content: content)
        r.scale = 2
        guard let cg = r.cgImage else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: url)
    }

    @MainActor static func render(to url: URL, dark: Bool) async {
        write(MenuContent(model: MenuModel(snapshot: await Snapshot.take())), to: url, dark: dark)
    }
}

@main
struct XQMenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @SwiftUI.State private var model = MenuModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Model

@MainActor @Observable
final class MenuModel {
    var snap: Snapshot?
    /// The job we are asking to confirm stopping
    var confirming: Int?
    /// The simulator loan (its UDID) or wait (#number) we are asking to confirm giving back, or "shutdown <UDID>"
    var confirmingSim: String?
    /// Simulators being shut down from the menu (UDIDs)
    var shuttingDown: Set<String> = []
    /// Policies and config files that can be chosen, and the ones in use
    var policies: [Policy.Choice] = []
    var policy = "cores"
    /// maxBootedSimulators in the config in use (nil: no limit)
    var maxBooted: Int?
    var configs: [String] = []
    var config = "default"
    /// Why the last choice failed
    var choiceError: String?
    /// Rendering to an image (--render): native menus cannot be drawn there, so they are shown as plain chips
    var rendering = false

    /// The menu is open (refresh often and fully) or closed (only the icon needs data)
    private var open = false
    private var busy = false
    private var lastRefresh = Date.distantPast
    private var lastSims = Date.distantPast
    @ObservationIgnored private var timer: Timer?
    /// The CPU time at the last refresh while the menu was closed: the next one records the sample since then
    @ObservationIgnored private var cpuReading: CPUHistory.Reading?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// A one-off snapshot (for --render; no timer)
    init(snapshot: Snapshot) {
        snap = snapshot
        rendering = true
        loadChoices()
    }

    init() {
        refresh(full: false)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 1
        // The menu's window becomes key when it opens and resigns when it closes
        let nc = NotificationCenter.default
        // (not the Settings window's)
        observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] n in
            // Delivered on the main queue
            nonisolated(unsafe) let window = n.object
            MainActor.assumeIsolated { if !SettingsWindow.owns(window) { self?.setOpen(true) } }
        })
        observers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] n in
            // Delivered on the main queue
            nonisolated(unsafe) let window = n.object
            MainActor.assumeIsolated { if !SettingsWindow.owns(window) { self?.setOpen(false) } }
        })
    }

    /// The menu's contents appeared (a second signal besides the window becoming key)
    func appeared() { if !rendering { setOpen(true) } }

    private func setOpen(_ value: Bool) {
        guard open != value else { return }
        open = value
        if value { refresh(full: true) } else { confirming = nil }
    }

    /// Open: every 2 s. Closed: every 10 s while something runs or waits (a wait to borrow a simulator too: the icon
    /// counts it), every 30 s when idle
    private func tick() {
        let idle = snap.map { $0.idle && $0.counts.waiting == 0 } ?? true
        let every: TimeInterval = open ? 2 : (idle ? 30 : 10)
        if Date().timeIntervalSince(lastRefresh) >= every - 0.5 { refresh(full: open) }
    }

    private func loadChoices() {
        policies = Policy.choices()
        policy = Policy.name(Store.config())
        maxBooted = Store.config().maxBootedSimulators
        configs = Store.configNames()
        config = Store.activeConfig.name
    }

    func refresh(full: Bool = true) {
        guard !busy else {
            Log.menu.debug("refresh skipped: the last one is still running")
            return
        }
        busy = true
        lastRefresh = Date()
        // simctl is a little slow: every 15 s while open, every 60 s while closed (enough for the idle shutdown)
        let withSims = Date().timeIntervalSince(lastSims) > (full ? 15 : 60)
        if withSims { lastSims = Date() }
        let previous = snap?.sims ?? []
        let reading = cpuReading
        Task.detached(priority: .utility) {
            let start = Date()
            // A light refresh takes no CPU sample of its own: it adds one to the last minute of samples (CPUHistory)
            // from the CPU time used since the last one, so that xq status has samples while nothing else measures.
            // A full refresh samples the CPU, and that sample is kept
            let nextReading = full ? CPUHistory.Reading.now() : CPUHistory.note(since: reading)
            var s = await Snapshot.take(sims: withSims, previousSims: previous, light: !full)
            // Shut down unused simulators (idleShutdownMinutes in the config; xq boots them again when borrowed)
            var stopped = 0
            // Only on a list and a process table made just now: when simctl or ps gave no answer in time (the kept
            // list is shown), nothing is shut down until a later refresh gets real answers
            if withSims, s.simsNote == nil, !s.late.contains(.processes) {
                stopped = await Sims.shutdownIdle(sims: s.sims, procs: s.procs).count
                if stopped > 0 { s = await Snapshot.take(sims: true, light: !full) }
            }
            let took = Int(Date().timeIntervalSince(start) * 1000)
            Log.menu.debug("""
                \(full ? "full" : "light", privacy: .public) refresh took \(took, privacy: .public) ms \
                (simulators listed: \(withSims, privacy: .public), shut down: \(stopped, privacy: .public), \
                running \(s.counts.running, privacy: .public), waiting \(Format.waiting(s.counts), privacy: .public))
                """)
            s.procs = ProcTable([])
            let choices = full ? Policy.choices() : nil
            let configs = full ? Store.configNames() : nil
            let policy = Policy.name(Store.config()), config = Store.activeConfig.name
            let maxBooted = Store.config().maxBootedSimulators
            await MainActor.run {
                // Keep the last full answer about room while the menu is closed
                if !full, let old = self.snap { s.policy = old.policy }
                // Between two lists the last one is shown again: if it was the kept list, it still is
                if !withSims, let old = self.snap {
                    s.simsAsOf = old.simsAsOf
                    if old.late.contains(.simulators) { s.late.insert(.simulators) }
                }
                self.snap = s
                self.cpuReading = nextReading
                if let choices { self.policies = choices }
                if let configs { self.configs = configs }
                self.policy = policy
                self.maxBooted = maxBooted
                self.config = config
                self.busy = false
            }
        }
    }

    /// Use a policy for everyone (written to the config in use)
    func choosePolicy(_ name: String) {
        do { try Policy.use(name); choiceError = nil } catch { choiceError = "\(error)" }
        refresh()
    }

    /// How many simulators may be booted at once, for everyone (nil: no limit)
    func chooseMaxBooted(_ n: Int?) {
        do { try Control.setMaxBootedSimulators(n, by: "menu"); choiceError = nil } catch { choiceError = "\(error)" }
        refresh()
    }

    /// Use a config file for everyone
    func chooseConfig(_ name: String) {
        do { try Store.useConfig(name); choiceError = nil } catch { choiceError = "\(error)" }
        refresh()
    }

    /// The same as xq cancel (logged as "(menu)")
    func stop(_ job: Job) {
        _ = try? Control.cancel(job.id, by: "menu")
        confirming = nil
        refresh()
    }

    /// Move to the front of the queue
    func front(_ job: Job) {
        _ = try? Control.front(job.id, by: "menu")
        refresh()
    }

    /// Let it past the room check (the same as xq admit)
    func admit(_ job: Job) {
        _ = try? Control.admit(job.id, reason: nil, by: "menu")
        refresh()
    }

    /// Let a wait for a simulator boot it without the room check (the same as xq admit)
    func admitSim(_ w: SimWait) {
        _ = try? Control.admitSim(w.id, reason: nil, by: "menu")
        refresh()
    }

    /// Return a simulator, or withdraw a wait for one: the same as xq sim give --force (logged as "(menu)")
    func giveSim(_ key: String) {
        _ = try? Control.giveSim(key, force: true, mine: { _ in true }, mineWait: { _ in true }, by: "menu")
        confirmingSim = nil
        refresh()
    }

    /// Shut down a simulator nobody has (refused if someone borrowed it in the meantime)
    func shutDownSim(_ sim: Sim) {
        confirmingSim = nil
        shuttingDown.insert(sim.udid)
        Task {
            do {
                try await Sims.shutdownNow(sim, by: "menu")
            } catch {
                // Someone borrowed it (or asked for it) between the click and now
                Log.sims.notice("menu: \(String(describing: error), privacy: .public)")
            }
            shuttingDown.remove(sim.udid)
            refresh()
        }
    }
}

// MARK: - Palette

/// Vivid system colors, one meaning each
enum Tint {
    static let running = Color.blue
    static let waiting = Color.orange
    static let idle = Color.teal
    static let ok = Color.green
    static let bad = Color.pink
    static let sim = Color.mint
    static let cpu = Color.blue
    static let builds = Color.purple
    static let memory = Color.teal

    /// Bar color: its own color until 75 %, then orange, then pink past 100 %
    static func level(_ base: Color, _ fraction: Double) -> Color {
        fraction >= 1 ? bad : fraction >= 0.75 ? waiting : base
    }
}

// MARK: - Menu bar icon

struct MenuLabel: View {
    let model: MenuModel

    var body: some View {
        // The same numbers as the header: running, then "+" everything that waits (jobs and waits for a simulator)
        let counts = model.snap?.counts ?? Snapshot.Counts()
        let badge = Format.badge(counts)
        HStack(spacing: 2) {
            Image(systemName: counts.busy > 0 ? "hammer.fill" : "hammer")
            if !badge.isEmpty { Text(badge).monospacedDigit() }
        }
    }
}

// MARK: - Window

/// Keeps the menu's window hanging from the menu bar, as tall as its contents.
/// While the menu is open, the system does not shrink its window when the contents get shorter: the contents were
/// centered in the old height and seemed to slide down each time a job left the menu. The contents are pinned to the
/// top (see MenuContent), and this view, laid out behind them with the same size, fits the window to them, keeping
/// its top edge where it is.
struct TopAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        private var fitting = false

        override func setFrameSize(_ newSize: NSSize) {
            let changed = abs(newSize.height - frame.height) > 0.5
            super.setFrameSize(newSize)
            if changed { scheduleFit() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleFit()
        }

        /// After the current layout pass, not inside it
        private func scheduleFit() {
            guard !fitting else { return }
            fitting = true
            Task { @MainActor [weak self] in
                self?.fitting = false
                self?.fit()
            }
        }

        private func fit() {
            guard let window, let host = window.contentView, frame.height > 0 else { return }
            let want = frame.height + host.safeAreaInsets.top + host.safeAreaInsets.bottom
            guard abs(host.bounds.height - want) > 0.5 else { return }
            var f = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: host.bounds.width, height: want))
            f.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - f.height)
            Log.menu.debug("fit the window to \(want, privacy: .public) pt (was \(host.bounds.height, privacy: .public) pt), top edge kept")
            window.setFrame(f, display: true)
        }
    }
}

// MARK: - Menu contents

struct MenuContent: View {
    @Bindable var model: MenuModel
    /// Heights of the sections, the header and the footer, measured as they are laid out (see scrolling)
    @SwiftUI.State private var sectionsHeight: CGFloat = 0
    @SwiftUI.State private var headerHeight: CGFloat = 0
    @SwiftUI.State private var footerHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snap = model.snap {
                Header(snap: snap)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                scrolling {
                    VStack(alignment: .leading, spacing: 14) {
                        MachinePanel(snap: snap)
                        choosers
                        jobs(snap)
                        sims(snap)
                        recent(snap)
                    }
                    .padding(14)
                }
            } else {
                Text("Loading").foregroundStyle(.secondary).padding(14)
            }
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Text("Same as `xq status`").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Settings") { SettingsWindow.show() }.buttonStyle(PillButtonStyle())
                    Button("Quit") { NSApp.terminate(nil) }.buttonStyle(PillButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
        .frame(width: 400)
        // Not when rendering to an image: an AppKit view cannot be drawn there
        .background { if !model.rendering { TopAnchor() } }
        // Pinned to the top while the window is taller than the contents (until TopAnchor fits the window)
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear { model.appeared() }
    }

    /// The sections scroll once the menu would be taller than the screen: the header and the footer stay in view.
    /// As tall as the sections otherwise (TopAnchor fits the window to it). Drawn whole when rendering to an image
    @ViewBuilder
    private func scrolling<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if model.rendering {
            content()
        } else {
            ScrollView(.vertical) {
                content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sectionsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(sectionsHeight, roomForSections))
        }
    }

    /// The height left for the sections on the screen below the menu bar, with a small gap at the bottom
    private var roomForSections: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return max(160, screen - headerHeight - footerHeight - 12)
    }

    // MARK: Policy and config

    private var choosers: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if model.rendering {
                    ChipLabel(title: "Policy", value: model.policy, tint: Tint.builds)
                    ChipLabel(title: "Sims", value: maxBootedText, tint: Tint.sim)
                    ChipLabel(title: "Config", value: model.config, tint: Tint.memory)
                } else {
                    Menu {
                        ForEach(model.policies, id: \.name) { c in
                            Toggle(isOn: Binding(get: { c.name == model.policy }, set: { _ in model.choosePolicy(c.name) })) {
                                Text("\(c.name)  (\(c.kind))")
                                Text(c.summary)
                            }
                        }
                    } label: {
                        ChipLabel(title: "Policy", value: model.policy, tint: Tint.builds)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                    // How many simulators may be booted at once (maxBootedSimulators; an agent may change it under
                    // the agent policy, and it shows here either way)
                    Menu {
                        Toggle("No limit", isOn: Binding(get: { model.maxBooted == nil }, set: { _ in model.chooseMaxBooted(nil) }))
                        ForEach(Array(Set(Array(1...8) + [model.maxBooted].compactMap { $0 })).sorted(), id: \.self) { n in
                            Toggle("At most \(n) booted", isOn: Binding(get: { model.maxBooted == n }, set: { _ in model.chooseMaxBooted(n) }))
                        }
                    } label: {
                        ChipLabel(title: "Sims", value: maxBootedText, tint: Tint.sim)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                    Menu {
                        ForEach(model.configs, id: \.self) { n in
                            Toggle(n, isOn: Binding(get: { n == model.config }, set: { _ in model.chooseConfig(n) }))
                        }
                    } label: {
                        ChipLabel(title: "Config", value: model.config, tint: Tint.memory)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                Spacer(minLength: 0)
            }
            if let e = model.choiceError { Text(e).font(.caption).foregroundStyle(Tint.bad) }
        }
    }

    /// The Sims chip: "≤ 4" or "no limit"
    private var maxBootedText: String { model.maxBooted.map { "≤ \($0)" } ?? "no limit" }

    // MARK: Jobs

    @ViewBuilder
    private func jobs(_ snap: Snapshot) -> some View {
        let st = snap.state
        // The section titles carry the numbers of the header and the icon (Snapshot.counts)
        let counts = snap.counts
        if counts.running + counts.waiting + counts.outside > 0 {
            VStack(alignment: .leading, spacing: 6) {
                if !st.running.isEmpty {
                    SectionTitle("Running", count: counts.running, tint: Tint.running)
                    ForEach(st.running) { j in jobCard(j, snap: snap) }
                }
                // Waiting jobs in queue order, then waits to borrow a simulator (each simulator has its own line)
                if counts.waiting > 0 {
                    SectionTitle("Waiting", count: counts.waiting, tint: Tint.waiting)
                        .padding(.top, st.running.isEmpty ? 0 : 6)
                    ForEach(st.waiting) { j in jobCard(j, snap: snap) }
                    ForEach(snap.simWaits, id: \.id) { w in simWaitCard(w, snap: snap) }
                }
                if !snap.foreign.isEmpty {
                    let roots = ProcTable.collapsed(snap.foreign)
                    SectionTitle("Outside xq", count: roots.count, tint: Tint.waiting).padding(.top, 6)
                    ForEach(roots, id: \.pid) { p in
                        Card(tint: Tint.waiting) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(p.displayName).font(.callout.weight(.semibold))
                                Text("pid \(p.pid)").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(Format.duration(p.elapsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text(Format.brief(p.args)).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(Tint.idle)
                Text("Nothing running or waiting").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func jobCard(_ j: Job, snap: Snapshot) -> some View {
        let running = j.phase == .running
        let tint = running ? Tint.running : Tint.waiting
        return Card(tint: tint) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("#\(j.id)").font(.callout.monospacedDigit().weight(.bold)).foregroundStyle(tint)
                Text(j.label).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Elapsed(since: running ? j.started : j.created)
                    .font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(running ? tint : .secondary)
            }
            if !running, snap.admitWaits.contains(where: { $0.id == j.id }) { NeedsAdmit() }
            if !running, let d = j.decision {
                Label(d.text, systemImage: d.kind == .admit ? "checkmark.circle.fill" : "pause.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(d.kind == .admit ? Tint.ok : Tint.waiting)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The simulator loans it uses (xq sim take, then xq run): one piece of work, so one card. The loan is
            // returned under Simulators
            ForEach(snap.loans(of: j), id: \.udid) { l in
                Label("\(l.name) · loan \(l.holder)", systemImage: "iphone")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Tint.sim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Text(meta(j, snap: snap)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                buttons(j, snap: snap, running: running)
            }
        }
    }

    /// A wait to borrow a simulator (xq sim take, sim_take): which simulator, why it waits, and Admit when it waits
    /// only for room to boot it
    private func simWaitCard(_ w: SimWait, snap: Snapshot) -> some View {
        Card(tint: Tint.waiting) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("#\(w.id)").font(.callout.monospacedDigit().weight(.bold)).foregroundStyle(Tint.waiting)
                Text(w.label).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Elapsed(since: w.since).font(.callout.monospacedDigit().weight(.medium)).foregroundStyle(.secondary)
            }
            if snap.admitWaits.contains(where: { $0.id == w.id }) { NeedsAdmit() }
            if let d = w.decision {
                Label(d.text, systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium)).foregroundStyle(Tint.ok).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                let place = Lending.place(of: w, in: snap.state)
                Text((["simulator \(w.name)"] + (place.of > 1 ? ["place \(place.place) of \(place.of)"] : [])
                      + [snap.simWaitText(w) ?? "lent at its next check"]).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if snap.simWaitNeedsRoom(w), model.confirmingSim != "#\(w.id)" {
                    Button("Admit") { model.admitSim(w) }.buttonStyle(PillButtonStyle(tint: Tint.ok))
                }
                simButtons("#\(w.id)", ask: "Cancel", confirm: "Cancel now") { model.giveSim("#\(w.id)") }
            }
        }
    }

    /// A waiting job that an admit would let start: the head of the queue, waiting for room (not for a job with the
    /// same DerivedData, a simulator or --solo), or held. Not while one of its simulators is lent or waited for by someone
    /// who came first (the admit is refused)
    private func admittable(_ j: Job, snap: Snapshot) -> Bool {
        guard j.phase == .waiting, !j.admitted, snap.state.waiting.first?.id == j.id else { return false }
        guard Control.lentSim(of: j, in: snap.state) == nil,
              !snap.state.simWaits.contains(where: { j.sims.contains($0.udid) && $0.id < j.id }) else { return false }
        return j.held || snap.headBlocker?.waitsForRoom(j) == true
    }

    private func meta(_ j: Job, snap: Snapshot) -> String {
        var parts: [String] = []
        if !j.label.contains(j.project) { parts.append(j.project) }
        if let x = j.xcode { parts.append(x.short) }
        if !j.sims.isEmpty { parts.append("\(j.sims.count) \(j.sims.count == 1 ? "sim" : "sims")") }
        // xq run could not tell whether it uses a simulator, so it borrowed none
        if j.sims.isEmpty, j.simsUnknown { parts.append("sims unknown") }
        // It uses a simulator lent to someone else (LateSims)
        if j.notes.contains(where: { $0.kind == "simConflict" }) { parts.append("sim conflict") }
        if j.solo { parts.append("solo") }
        // A take holds the turn without a command (xq take, the MCP tool take)
        if j.isTake {
            parts.append("turn taken" + (j.phase == .running ? j.until.map { ", ends in " + Format.duration(max(0, Int($0.timeIntervalSinceNow))) } ?? "" : ""))
        }
        if let u = j.usage, u.samples > 0, u.cores + u.gb >= 0.1 { parts.append(String(format: "%.1f cores · %.1f GB", u.cores, u.gb)) }
        if j.phase == .waiting {
            // The head of the queue also says why (other waiting jobs wait for it)
            if snap.state.waiting.first?.id == j.id, let b = snap.headBlocker, !j.held {
                parts.append(b.text.hasPrefix("waiting") ? b.text : "waiting: " + b.text)
            } else {
                parts.append("waiting")
            }
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func buttons(_ j: Job, snap: Snapshot, running: Bool) -> some View {
        if model.confirming == j.id {
            Button("Keep") { model.confirming = nil }.buttonStyle(PillButtonStyle())
            Button(running ? "Stop now" : "Cancel now") { model.stop(j) }.buttonStyle(PillButtonStyle(tint: Tint.bad, filled: true))
        } else {
            if !running, snap.state.waiting.first?.id != j.id {
                Button("To front") { model.front(j) }.buttonStyle(PillButtonStyle(tint: Tint.running))
            }
            if admittable(j, snap: snap) {
                Button("Admit") { model.admit(j) }.buttonStyle(PillButtonStyle(tint: Tint.ok))
            }
            Button(running ? "Stop" : "Cancel") { model.confirming = j.id }.buttonStyle(PillButtonStyle(tint: Tint.bad))
        }
    }

    // MARK: Simulators

    @ViewBuilder
    private func sims(_ snap: Snapshot) -> some View {
        let sims = snap.notableSims
        if !sims.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("Simulators", count: sims.count, tint: Tint.sim)
                // The kept list, when simctl gave no answer in time
                if let note = snap.simsNote {
                    Text(note.prefix(1).uppercased() + note.dropFirst()).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(sims, id: \.udid) { s in
                    HStack(spacing: 8) {
                        Circle().fill(s.booted ? Tint.ok : Color.secondary.opacity(0.35)).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(s.name).font(.callout.weight(.medium))
                                Text(s.os).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(simStatus(s, snap: snap)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 6)
                        // A job's simulator is returned when the job ends (stop the job instead). One that is lent,
                        // asked for or waited for is not shut down
                        if let l = snap.lease(s.udid), l.jobId == nil {
                            simButtons(l.udid, ask: "Return", confirm: "Return now") { model.giveSim(l.udid) }
                        } else if model.shuttingDown.contains(s.udid) {
                            Text("shutting down").font(.caption).foregroundStyle(.secondary)
                        } else if snap.canShutDown(s) {
                            simButtons("shutdown \(s.udid)", ask: "Shut down", confirm: "Shut down now") { model.shutDownSim(s) }
                        }
                    }
                    // Who waits for it, in order (why, Admit and Cancel are on its card under Waiting)
                    ForEach(Lending.line(for: s.udid, in: snap.state), id: \.id) { w in
                        HStack(spacing: 6) {
                            Text("#\(w.id)").font(.caption.monospacedDigit().weight(.bold)).foregroundStyle(Tint.waiting)
                            Text(w.label).font(.caption).fixedSize(horizontal: false, vertical: true)
                            Text(w.admitted ? "admitted" : "waiting").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.leading, 16)
                    }
                }
            }
        }
    }

    /// Give back a loan, withdraw a wait or shut a simulator down, after a Keep / confirm step (as Stop does for jobs)
    @ViewBuilder
    private func simButtons(_ key: String, ask: String, confirm: String, action: @escaping () -> Void) -> some View {
        if model.confirmingSim == key {
            Button("Keep") { model.confirmingSim = nil }.buttonStyle(PillButtonStyle())
            Button(confirm, action: action).buttonStyle(PillButtonStyle(tint: Tint.bad, filled: true))
        } else {
            Button(ask) { model.confirmingSim = key }.buttonStyle(PillButtonStyle(tint: Tint.bad))
        }
    }

    /// The status part of Format.simLine (without the name and UDID, and without who waits: listed below it)
    private func simStatus(_ s: Sim, snap: Snapshot) -> String {
        var line = Format.simLine(s, in: snap)
        if let r = line.range(of: "  ") { line = String(line[r.upperBound...]) }
        if let r = line.range(of: ", waiting: ") { line = String(line[..<r.lowerBound]) }
        return line
    }

    // MARK: Recent

    @ViewBuilder
    private func recent(_ snap: Snapshot) -> some View {
        let recent = Array(snap.state.history.suffix(5).reversed())
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                SectionTitle("Recent", count: nil, tint: .secondary)
                ForEach(recent, id: \.id) { d in
                    let ok = d.status == 0
                    // Cancelled, or stopped by a signal from outside (stopped (SIGTERM)): neither a success nor a failure
                    let icon = ok ? "checkmark.circle.fill" : d.status == nil ? "minus.circle.fill"
                        : d.stopped ? "stop.circle.fill" : "xmark.circle.fill"
                    HStack(spacing: 6) {
                        Image(systemName: icon)
                            .foregroundStyle(ok ? Tint.ok : d.failed ? Tint.bad : Color.secondary)
                        Text("#\(d.id)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(d.label).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Text(ok ? (d.started.map { Format.duration(Int(d.ended.timeIntervalSince($0))) } ?? "") : Format.status(d))
                            .font(.caption.monospacedDigit())
                            .fixedSize()
                            .foregroundStyle(d.failed ? Tint.bad : Color.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - Header

/// Colored band at the top: what xq is doing, and whether one more job fits
struct Header: View {
    let snap: Snapshot

    var body: some View {
        // One count everywhere (Snapshot.counts): waiting is the jobs and the waits to borrow a simulator, as the
        // Waiting section lists them
        let counts = snap.counts
        let (running, waiting) = (counts.busy, counts.waiting)
        let (from, to): (Color, Color) = running > 0 ? (.blue, .purple) : waiting > 0 ? (.orange, .pink) : (.teal, .green)
        HStack(spacing: 10) {
            Image(systemName: running > 0 ? "hammer.fill" : "hammer")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.22)))
            VStack(alignment: .leading, spacing: 1) {
                Text("xq").font(.headline)
                Text(Format.summary(counts)).font(.caption).opacity(0.9)
                // Under the agent policy: how many wait for an admit (someone has to act)
                let admits = snap.admitWaits.count
                if admits > 0 {
                    Label("\(admits) \(admits == 1 ? "needs" : "need") an admit", systemImage: "hand.raised.fill")
                        .font(.caption.weight(.bold))
                }
            }
            Spacer(minLength: 8)
            let room = snap.room
            HStack(spacing: 4) {
                Image(systemName: room.fits ? "plus.circle.fill" : "hourglass")
                Text(room.fits ? "Room for one more" : "Next one waits")
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(.white.opacity(0.22)))
            .help(room.reason)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        // The menu's window keeps a strip at the top for its hidden title bar. Only the background reaches into it:
        // letting the layout ignore the safe area there makes the window move away from the menu bar
        .background(LinearGradient(colors: [from, to], startPoint: .leading, endPoint: .trailing).ignoresSafeArea(edges: .top))
    }
}

// MARK: - Machine

/// CPU, builds and memory as bars, then pressure, heat and the reason about room
struct MachinePanel: View {
    let snap: Snapshot

    var body: some View {
        let r = snap.resources
        let used = r.totalGB - r.availableGB
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let busy = r.busyCores {
                    Meter(title: "CPU", value: String(format: "%.1f / %d", busy, r.cores), fraction: busy / Double(r.cores), tint: Tint.cpu)
                } else {
                    Meter(title: "Load", value: String(format: "%.1f / %d", r.load1, r.cores), fraction: r.load1 / Double(r.cores), tint: Tint.cpu)
                }
                Meter(title: "Builds + sims", value: String(format: "%.1f cores", snap.buildCores),
                      fraction: snap.buildCores / Double(max(1, r.cores)), tint: Tint.builds)
                Meter(title: "Memory", value: String(format: "%.0f / %.0f GB", used, r.totalGB), fraction: used / max(1, r.totalGB), tint: Tint.memory)
            }
            HStack(spacing: 6) {
                StatusDot(text: "Memory \(Resources.pressureWord(r.memoryPressure))", tint: r.memoryPressure >= 4 ? Tint.bad : r.memoryPressure >= 2 ? Tint.waiting : Tint.ok)
                StatusDot(text: "Thermal \(Resources.thermalWord(r.thermal))", tint: r.thermal >= 2 ? Tint.bad : r.thermal == 1 ? Tint.waiting : Tint.ok)
                // Facts about the last minute of CPU samples (the full lines are in xq status)
                if r.cpuNearFull { StatusDot(text: "CPU full", tint: Tint.bad) }
                if r.efficiencyFull { StatusDot(text: "E-cores full", tint: Tint.waiting) }
                Spacer(minLength: 0)
            }
            let room = snap.room
            if !room.reason.isEmpty {
                Text((Policy.isCustom(snap.config) || Policy.byAgent(snap.config) ? Policy.name(snap.config) + ": " : "") + room.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct Meter: View {
    let title: String
    let value: String
    let fraction: Double
    let tint: Color

    var body: some View {
        let f = max(0, fraction)
        let color = Tint.level(tint, f)
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            Text(value).font(.callout.monospacedDigit().weight(.semibold)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.6)
            Capsule().fill(color.opacity(0.18))
                .frame(height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { g in Capsule().fill(color).frame(width: max(5, g.size.width * min(f, 1))) }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatusDot: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text).font(.caption)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.12)))
    }
}

// MARK: - Small pieces

struct SectionTitle: View {
    let title: String
    let count: Int?
    let tint: Color

    init(_ title: String, count: Int?, tint: Color) {
        self.title = title
        self.count = count
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(title.uppercased()).font(.caption2.weight(.bold)).tracking(0.6).foregroundStyle(tint)
            if let count {
                Text("\(count)").font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(tint))
            }
        }
    }
}

/// A job: colored stripe on the left, tinted background
struct Card<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) { content }
            .padding(.vertical, 8)
            .padding(.leading, 12)
            .padding(.trailing, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.09)))
            .overlay(alignment: .leading) {
                UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 9).fill(tint).frame(width: 4)
            }
    }
}

/// The mark of a job, a turn or a simulator boot that waits for an admit (AdmitWaits): only the admit stops it
struct NeedsAdmit: View {
    var body: some View {
        Label("Needs an admit", systemImage: "hand.raised.fill")
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Tint.waiting))
            .fixedSize()
    }
}

/// Time since a date that counts up by itself (no redraw of the menu)
struct Elapsed: View {
    let since: Date?

    var body: some View {
        if let since { Text(since, style: .timer) } else { Text("") }
    }
}

/// "Title value" capsule used for the policy and config menus
struct ChipLabel: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).foregroundStyle(tint)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(tint)
        }
        .font(.caption)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(tint.opacity(0.12)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 0.5))
        .contentShape(Capsule())
    }
}

/// Menu button (drawn purely in SwiftUI, so it does not turn into ⊘ when rendered to an image)
struct PillButtonStyle: ButtonStyle {
    var tint: Color = .primary
    var filled = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.semibold))
            .foregroundStyle(filled ? Color.white : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(filled ? tint : tint.opacity(configuration.isPressed ? 0.24 : 0.12)))
            .overlay(Capsule().strokeBorder(tint.opacity(filled ? 0 : 0.3), lineWidth: 0.5))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
