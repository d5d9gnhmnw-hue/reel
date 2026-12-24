import AppKit
import SwiftUI

/// Import… on the shortcut editor. A file that can only be added to what is in use is merged at once. Otherwise this sheet offers Merge
/// (each conflict keeps the owner's key or takes the file's) or Replace (the file's set in place of the owner's).
@MainActor
enum ShortcutImportFlow {
    static func run(data: Data, editor: ShortcutEditor) {
        let plan: ShortcutImportPlan
        let replacement: ShortcutReplacementPlan
        do {
            plan = try editor.planImport(data)
            replacement = try editor.planReplacement(data)
        } catch {
            editor.message = error.localizedDescription
            return
        }
        guard needsSheet(plan, replacement), let window = KeyboardShortcutsWindow.current else {
            guard !plan.changes.isEmpty else {
                editor.message = plan.unchanged > 0 ? "Nothing to import: every shortcut in the file is already in use." : "The file holds no shortcuts that can be used."
                return
            }
            editor.applyImport(plan, choices: [:])
            return
        }
        let model = ShortcutImportChoices(plan: plan, replacement: replacement)
        var sheet: NSWindow?
        let controller = NSHostingController(rootView: ShortcutImportSheet(model: model) { apply in
            if apply {
                if model.mode == .replace { editor.importData(data) } else { editor.applyImport(plan, choices: model.choices) }
            }
            if let sheet { window.endSheet(sheet) }
        })
        controller.sizingOptions = []
        let host = NSWindow(contentViewController: controller)
        host.setContentSize(ShortcutImportSheet.size)
        host.styleMask = [.titled]
        sheet = host
        window.beginSheet(host)
    }

    /// Whether there is anything to ask: a conflict to settle, or keys of the owner's that replacing would take back. A file with nothing
    /// usable in it asks nothing (and replaces nothing).
    static func needsSheet(_ plan: ShortcutImportPlan, _ replacement: ShortcutReplacementPlan) -> Bool {
        if !plan.conflicts.isEmpty { return true }
        return !replacement.restored.isEmpty && (!plan.changes.isEmpty || plan.unchanged > 0)
    }
}

@MainActor
@Observable
final class ShortcutImportChoices {
    let plan: ShortcutImportPlan
    let replacement: ShortcutReplacementPlan
    var mode = ShortcutImportMode.merge
    var choices: [String: ShortcutImportChoice] = [:]
    init(plan: ShortcutImportPlan, replacement: ShortcutReplacementPlan) { self.plan = plan; self.replacement = replacement }
    func useFileForAll() { for change in plan.conflicts { choices[change.id] = .useFile } }
    func keepMineForAll() { choices = [:] }
}

struct ShortcutImportSheet: View {
    let model: ShortcutImportChoices
    var finish: (Bool) -> Void

    static let size = CGSize(width: 560, height: 420)
    static let rowHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Import Shortcuts").font(.headline).foregroundStyle(.hdrPrimary)
                    Spacer()
                    Picker("", selection: Binding(get: { model.mode }, set: { model.mode = $0 })) {
                        Text("Merge").tag(ShortcutImportMode.merge)
                        Text("Replace").tag(ShortcutImportMode.replace)
                    }
                    .hdrControl()
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                    .accessibilityLabel("Merge with mine or replace mine")
                }
                Text(explanation)
                    .font(.footnote).foregroundStyle(.hdrSecondary).lineLimit(2, reservesSpace: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            HDRDivider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if model.mode == .merge {
                        ForEach(model.plan.conflicts) { change in
                            row(change).frame(height: Self.rowHeight)
                        }
                    } else {
                        ForEach(model.replacement.restored) { change in
                            restoredRow(change).frame(height: Self.rowHeight)
                        }
                    }
                }
            }
            .accessibilityLabel(model.mode == .merge ? "Conflicting shortcuts" : "Shortcuts that go back to default")
            HDRDivider()
            HStack(spacing: 8) {
                Button("Keep All Mine") { model.keepMineForAll() }.disabled(model.mode == .replace || model.plan.conflicts.isEmpty)
                Button("Use File for All") { model.useFileForAll() }.disabled(model.mode == .replace || model.plan.conflicts.isEmpty)
                Spacer()
                Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction)
                Button("Import") { finish(true) }.keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
            .padding(.horizontal, 16)
            .frame(height: 44)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
    }

    private var explanation: String {
        switch model.mode {
        case .merge: model.plan.summary + (model.plan.conflicts.isEmpty ? " Your other shortcuts stay." : " Pick which key stays for each conflict. The rest are added.")
        case .replace: model.replacement.summary
        }
    }

    private func restoredRow(_ change: ShortcutReplacementPlan.Restored) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(change.name).foregroundStyle(.hdrPrimary).lineLimit(1)
                Text("Yours: \(change.mine.isNone ? "no key" : change.mine.dump). After: \(change.after.isNone ? "no key" : change.after.dump).")
                    .font(.caption).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
    }

    private func row(_ change: ShortcutImportPlan.Change) -> some View {
        let mineText: String, fileText = change.incoming.isNone ? "no key" : change.incoming.dump
        var note: String
        switch change.kind {
        case .differsFromMine(let mine): mineText = mine.isNone ? "no key" : mine.dump; note = "Yours: \(mineText). File: \(fileText)."
        case .keyHeldBy(_, let name): mineText = "default"; note = "\(fileText) is used by \(name); taking it leaves that command without a key."
        case .addition: mineText = ""; note = ""
        }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(change.name).foregroundStyle(.hdrPrimary).lineLimit(1)
                Text(note).font(.caption).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Picker("", selection: Binding(get: { model.choices[change.id] ?? .keepMine }, set: { model.choices[change.id] = $0 })) {
                Text("Keep mine").tag(ShortcutImportChoice.keepMine)
                Text("Use file's").tag(ShortcutImportChoice.useFile)
            }
            .hdrControl()
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            .accessibilityLabel("Choice for \(change.name)")
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
    }
}

/// The mouse and trackpad actions at the end of the editable list: shown for reference, not rebindable (Settings ▸ Gestures switches the
/// trackpad ones on and off).
struct ShortcutPointerSection: View {
    let query: String

    static func rows(matching query: String) -> [ShortcutPointerList.Row] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return ShortcutPointerList.rows }
        return ShortcutPointerList.rows.filter { row in
            let hay = "\(row.group) \(row.action) \(row.how)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    var body: some View {
        let rows = Self.rows(matching: query)
        if !rows.isEmpty {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("Mouse and trackpad (fixed)")
                    .font(.headline)
                    .foregroundStyle(.hdrPrimary)
                    .frame(height: KeyboardShortcutsView.headerHeight, alignment: .bottom)
                    .padding(.horizontal, 16)
                    .accessibilityAddTraits(.isHeader)
                ForEach(rows.indices, id: \.self) { index in
                    HStack {
                        Text("\(rows[index].group): \(rows[index].action)").foregroundStyle(.hdrTertiary).lineLimit(1)
                        Spacer(minLength: 12)
                        Text(rows[index].how).font(.callout).foregroundStyle(.hdrTertiary).lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: KeyboardShortcutsView.rowHeight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(rows[index].group): \(rows[index].action), \(rows[index].how), cannot be changed")
                }
            }
            .padding(.bottom, 8)
        }
    }
}
