import MacSanityCore
import SwiftUI

struct ConfirmSheet: View {
    let model: CleanerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            Text("You can put items back from the Trash or from History. Space is freed when the Trash is emptied.")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.toCleanCategories, id: \.self) { c in
                    HStack {
                        Label(c.title, systemImage: c.symbol)
                        Spacer()
                        Text(Bytes.format(model.selectedSize(in: c))).monospacedDigit()
                    }
                }
            }
            .padding(12)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))

            let careful = model.toClean.filter { $0.safety == .careful }
            if !careful.isEmpty {
                warning("exclamationmark.triangle.fill", .red,
                        "\(careful.count) item(s) marked Careful are selected: " + careful.prefix(3).map(\.title).joined(separator: ", "))
            }
            let apps = model.appsToQuit
            if !apps.isEmpty {
                warning("app.badge", .orange, ListFormatter.localizedString(byJoining: apps.map(\.name))
                        + (apps.count == 1 ? " is" : " are") + " open and will quit first (you can save any documents).")
            }
            if !model.busyTools.isEmpty {
                warning("hammer.fill", .orange, "Running now: \(model.busyTools.joined(separator: ", ")). Let builds finish before cleaning their folders.")
            }
            if !model.commandsToRun.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("These cleanup commands will run:").font(.callout)
                    ForEach(model.commandsToRun, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                }
            }
            if model.needsAdmin {
                warning("lock.fill", .secondary, "Some items are system-wide; macOS will ask for your admin password once.")
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.showConfirm = false }.keyboardShortcut(.cancelAction)
                Button(apps.isEmpty ? "Move to Trash" : "Quit & Move to Trash") { Task { await model.clean() } }
                    .disabled(!model.canClean)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private var title: String {
        let n = model.toClean.count
        let what = model.toCleanTotal > 0 ? Bytes.format(model.toCleanTotal) : (n == 1 ? "1 item" : "\(n) items")
        return "Move \(what) to the Trash?"
    }

    private func warning(_ symbol: String, _ color: Color, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}

/// The result of a cleanup, as a bar over the bottom of the window — not a
/// dialog. One click puts everything back; emptying the Trash is up to you.
struct NoticeBar: View {
    @Bindable var model: CleanerModel
    let notice: CleanupNotice

    var body: some View {
        let outcome = notice.outcome
        let problems = notice.problems
        HStack(spacing: 12) {
            Image(systemName: problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(problems.isEmpty ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 1) {
                Text(headline).fontWeight(.medium)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 16)
            if !problems.isEmpty {
                Button("Details") { model.showNoticeDetails.toggle() }
                    .popover(isPresented: $model.showNoticeDetails, arrowEdge: .top) {
                        NoticeDetails(model: model, problems: problems)
                    }
            }
            if notice.undoFailures == nil && !notice.undoable.isEmpty && !Remover.isDryRun {
                Button("Undo") { Task { await model.undoLastCleanup() } }
                    .disabled(model.undoing)
                    .help(notice.undoable.count == 1 ? "Put the item back where it was" : "Put the \(notice.undoable.count) items back where they were")
            }
            Button {
                model.dismissNotice()
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 10)
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.6)))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }

    private var headline: String {
        let outcome = notice.outcome
        if let undoFailures = notice.undoFailures {
            let back = notice.undoable.count - undoFailures.count
            return back > 0 ? "Put back \(back == 1 ? "1 item" : "\(back) items")" : "Nothing was put back"
        }
        if Remover.isDryRun { return "Dry run — nothing was moved" }
        if outcome.movedBytes > 0 { return "Moved \(Bytes.text(outcome.movedBytes)) to the Trash" }
        let n = outcome.entries.count
        return n == 0 ? "Nothing was cleaned" : "Cleaned \(n == 1 ? "1 item" : "\(n) items")"
    }

    private var detail: String? {
        let issues = notice.problems.reduce(0) { $0 + $1.lines.count }
        if issues > 0 { return "\(issues) item\(issues == 1 ? "" : "s") need\(issues == 1 ? "s" : "") a look" }
        if notice.undoFailures != nil { return nil }
        return notice.undoable.isEmpty ? nil : "Space is freed when you empty the Trash."
    }
}

struct NoticeDetails: View {
    let model: CleanerModel
    let problems: [(title: String, lines: [String])]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(problems, id: \.title) { problem in
                VStack(alignment: .leading, spacing: 4) {
                    Text(problem.title).font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(problem.lines, id: \.self) {
                                Text($0).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }
            HStack {
                Spacer()
                Button("Open History") {
                    model.dismissNotice()
                    model.refreshHistory()
                    model.section = .history
                }
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}
