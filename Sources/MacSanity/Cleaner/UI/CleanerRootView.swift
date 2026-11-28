import AppKit
import MacSanityCore
import SwiftUI

struct CleanerRootView: View {
    @Bindable var model: CleanerModel

    var body: some View {
        NavigationSplitView {
            CleanerSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
        } detail: {
            CleanerDetail(model: model)
                .searchable(text: $model.query, placement: .toolbar, prompt: "Filter findings")
                .overlay(alignment: .bottom) {
                    if let notice = model.notice {
                        NoticeBar(model: model, notice: notice)
                            .padding(16)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.snappy, value: model.notice?.id)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.phase == .cleaning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(model.status).foregroundStyle(.secondary)
                    }
                }
                if model.phase != .scanning {
                    refreshButton
                }
                // In a category pane, clean only what's checked in that pane.
                if case .category(let c) = model.section, model.result != nil {
                    let picked = model.selectedFindings(in: c)
                    if !picked.isEmpty {
                        Button {
                            model.reviewAndClean(in: c)
                        } label: {
                            let size = model.selectedSize(in: c)
                            Text("Clean " + (size > 0 ? Bytes.text(size) : picked.count == 1 ? "1 Item" : "\(picked.count) Items"))
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.delete, modifiers: .command)
                        .disabled(!model.canClean)
                        .help("Move the \(picked.count) selected in \(c.title) to the Trash (⌘⌫)")
                    }
                }
            }
        }
        .sheet(isPresented: $model.showConfirm) { ConfirmSheet(model: model) }
    }

    /// Rescans only what the current section shows (everything on the Overview).
    /// While that section is rescanning, it stops it instead.
    @ViewBuilder private var refreshButton: some View {
        if model.isRefreshingCurrentSection && model.section != .uninstall {
            Button {
                model.stopRefreshingCurrentSection()
            } label: {
                Label("Stop", systemImage: "xmark")
            }
            .help("Stop rescanning")
            .keyboardShortcut(".", modifiers: .command)
        } else {
            Button {
                model.refreshCurrentSection()
            } label: {
                Label(model.result == nil ? "Scan" : "Rescan", systemImage: "arrow.clockwise")
            }
            .help(model.refreshHelp + " (⌘R)")
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!model.canRefreshCurrentSection)
        }
    }
}

struct CleanerSidebar: View {
    @Bindable var model: CleanerModel

    var body: some View {
        List(selection: $model.section) {
            Section {
                Label("Overview", systemImage: "gauge.with.dots.needle.33percent").tag(CleanerSection.overview)
                Label("Disk Map", systemImage: "chart.bar.doc.horizontal").tag(CleanerSection.diskMap)
            }
            Section("Findings") {
                ForEach(CleanerCategory.displayOrder, id: \.self) { category in
                    SidebarCategoryRow(model: model, category: category)
                        .tag(CleanerSection.category(category))
                }
            }
            Section {
                Label("Uninstall an App…", systemImage: "trash").tag(CleanerSection.uninstall)
                Label("History", systemImage: "clock.arrow.circlepath").tag(CleanerSection.history)
            }
        }
        .listStyle(.sidebar)
    }
}

struct SidebarCategoryRow: View {
    let model: CleanerModel
    let category: CleanerCategory

    var body: some View {
        HStack {
            Label(category.title, systemImage: category.symbol)
                // Nothing found: still reachable, but quieter.
                .opacity(model.result != nil && model.count(in: category) == 0 && !model.isRefreshing(category) ? 0.5 : 1)
            Spacer()
            trailing
        }
    }

    @ViewBuilder private var trailing: some View {
        let state = model.progress[category]?.state
        if (model.phase == .scanning && state == .scanning) || model.isRefreshing(category) {
            ProgressView().controlSize(.mini)
        } else if model.result != nil {
            if model.count(in: category) > 0 {
                Text(model.summary(in: category)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

struct CleanerDetail: View {
    let model: CleanerModel

    var body: some View {
        switch model.section ?? .overview {
        case .overview: OverviewView(model: model)
        case .diskMap: DiskMapView(model: model)
        case .category(let c): FindingListView(model: model, category: c)
        case .uninstall: UninstallView(model: model)
        case .history: HistoryView(model: model)
        }
    }
}

/// Shown while a section has nothing to show yet.
struct ScanPlaceholder: View {
    let model: CleanerModel

    var body: some View {
        Group {
            if model.phase == .scanning {
                ScanningView(model: model)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "sparkles").font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
                    Text("See what you can clean").font(.title3)
                    Button("Scan") { model.startScan() }.buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SafetyBadge: View {
    let safety: Safety

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .help(help)
    }

    private var label: String {
        switch safety { case .safe: "Safe"; case .review: "Review"; case .careful: "Careful" }
    }
    private var color: Color {
        switch safety { case .safe: .green; case .review: .orange; case .careful: .red }
    }
    private var help: String {
        switch safety {
        case .safe: "Rebuilt or re-downloaded automatically. Preselected."
        case .review: "Probably not needed, but take a look first."
        case .careful: "May contain something you want. Check before removing."
        }
    }
}

/// A native checkbox with a mixed state, for "all of these" (a group, a list).
/// Clicking it calls `action`; the model decides the new state.
struct TriStateCheckbox: NSViewRepresentable {
    let state: CheckState
    var title = ""
    var accessibilityLabel = ""
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        button.allowsMixedState = true
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let value: NSControl.StateValue = switch state { case .on: .on; case .off: .off; case .mixed: .mixed }
        context.coordinator.action = action
        context.coordinator.state = value
        button.title = title
        button.state = value
        button.isEnabled = context.environment.isEnabled
        button.controlSize = switch context.environment.controlSize {
        case .mini: .mini
        case .small: .small
        case .large: .large
        default: .regular
        }
        if !accessibilityLabel.isEmpty { button.setAccessibilityLabel(accessibilityLabel) }
    }

    @MainActor final class Coordinator: NSObject {
        var action: () -> Void = {}
        var state: NSControl.StateValue = .off

        @objc func clicked(_ sender: NSButton) {
            sender.state = state   // undo the button's own cycling; the next update sets the real state
            action()
        }
    }
}
