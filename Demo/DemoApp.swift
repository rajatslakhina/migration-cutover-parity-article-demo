import CutoverKit
import CutoverSample
import SwiftUI

/// Launch with `-screen cutover` to open the cutover timeline; anything else opens the
/// parity view. Add `-scroll bottom` to open scrolled to the end (used for screenshots).
/// The segmented control switches between screens.
@main
struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            RootView(screen: UserDefaults.standard.string(forKey: "screen") == "cutover" ? .cutover : .parity)
        }
    }
}

enum Screen: String, CaseIterable, Identifiable {
    case parity = "Parity by build"
    case cutover = "Cutover"
    var id: Self { self }
}

struct RootView: View {
    @State var screen: Screen
    @State private var rows: [Scenarios.ParityRow] = []
    @State private var story: Scenarios.CutoverStory?
    @State private var failure: String?
    private let scrollToEnd = UserDefaults.standard.string(forKey: "scroll") == "bottom"

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView("Replay failed", systemImage: "exclamationmark.triangle", description: Text(failure))
                } else if screen == .parity {
                    ParityList(rows: rows, scrollToEnd: scrollToEnd)
                } else {
                    CutoverTimeline(story: story, scrollToEnd: scrollToEnd)
                }
            }
            .navigationTitle("Cutover Parity")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top) {
                Picker("Screen", selection: $screen) {
                    ForEach(Screen.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
                .background(.bar)
            }
        }
        .task {
            do {
                rows = try await Scenarios.parityRows()
                story = try await Scenarios.cutoverStory()
            } catch {
                failure = String(describing: error)
            }
        }
    }
}

struct ParityList: View {
    let rows: [Scenarios.ParityRow]
    let scrollToEnd: Bool

    var body: some View {
        ScrollViewReader { proxy in
        List {
            Section {
                Text("The same 240 requests, replayed in shadow mode against four simulated builds of a rewrite, each with a bug typical of an agent-written port. The legacy path serves; the new path is only compared.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(rows, id: \.build) { row in
                Section("Build \(row.build.rawValue): \(row.build.note)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(row.window.matched) of \(row.window.total) matched")
                            .font(.headline)
                        ProgressView(value: row.window.matchRate)
                            .tint(row.window.matched == row.window.total ? .green : .orange)
                    }
                    ForEach(row.window.groupsByCount, id: \.fingerprint) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(entry.group.count)× \(entry.fingerprint.description)")
                                .font(.system(.footnote, design: .monospaced))
                            Text(entry.group.kinds.sorted().joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Label(gateText(row.decision), systemImage: gateSymbol(row.decision))
                        .font(.footnote)
                        .foregroundStyle(gateColor(row.decision))
                }
            }
            EndMarker()
        }
        .onChange(of: rows.count) {
            if scrollToEnd, !rows.isEmpty { EndMarker.scroll(proxy) }
        }
        }
    }

    private func gateSymbol(_ decision: GateDecision) -> String {
        if case .advance = decision { return "arrow.up.right.circle.fill" }
        return "hand.raised.fill"
    }

    private func gateColor(_ decision: GateDecision) -> Color {
        if case .advance = decision { return .green }
        return .red
    }

    private func gateText(_ decision: GateDecision) -> String {
        switch decision {
        case let .advance(from, to): "Gate: advance \(from)% → \(to)%"
        case let .hold(reasons): "Gate: hold (\(reasons.count) reason\(reasons.count == 1 ? "" : "s"))"
        }
    }
}

struct CutoverTimeline: View {
    let story: Scenarios.CutoverStory?
    let scrollToEnd: Bool

    var body: some View {
        ScrollViewReader { proxy in
        List {
            if let story {
                Section {
                    Text("Build 4 in shadow. The iOS lead accepts the deliberate X-Client header, a clean window opens 1%, then a query with a slash shows up.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Events") {
                    ForEach(Array(story.events.enumerated()), id: \.offset) { index, event in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: symbol(event.kind))
                                .foregroundStyle(color(event.kind))
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(index + 1). \(event.kind.rawValue)").font(.subheadline.bold())
                                Text(event.detail)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Ramp window (240 requests)") {
                    LabeledContent("Served by new path", value: "\(story.rampServedByPath["candidate", default: 0])")
                    LabeledContent("Served by legacy", value: "\(story.rampServedByPath["legacy", default: 0])")
                    LabeledContent("Stage now", value: "\(story.finalPercent)%" + (story.finalPercent == 0 ? " (shadow)" : ""))
                }
                EndMarker()
            } else {
                ProgressView()
            }
        }
        .onChange(of: story == nil) {
            if scrollToEnd, story != nil { EndMarker.scroll(proxy) }
        }
        }
    }

    private func symbol(_ kind: Scenarios.Controller.Event.Kind) -> String {
        switch kind {
        case .newFingerprint: "exclamationmark.magnifyingglass"
        case .accepted, .restored: "checkmark.seal"
        case .advanced, .stageSet: "arrow.up.right.circle"
        case .held: "hand.raised"
        case .rolledBack: "arrow.uturn.backward.circle.fill"
        case .deployed: "shippingbox"
        case .candidateDisabled: "power"
        case .candidateEnabled: "power.circle"
        }
    }

    private func color(_ kind: Scenarios.Controller.Event.Kind) -> Color {
        switch kind {
        case .rolledBack, .newFingerprint: .red
        case .accepted, .restored, .advanced, .stageSet: .green
        case .held: .orange
        case .deployed: .blue
        case .candidateDisabled: .red
        case .candidateEnabled: .green
        }
    }
}

/// An invisible last row, so `-scroll bottom` can scroll to the true end of a list.
struct EndMarker: View {
    var body: some View {
        Color.clear
            .frame(height: 1)
            .listRowBackground(Color.clear)
            .id("end")
    }

    /// Waits a moment for the list to lay out its rows, then scrolls to the end.
    @MainActor
    static func scroll(_ proxy: ScrollViewProxy) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            proxy.scrollTo("end", anchor: .bottom)
        }
    }
}
