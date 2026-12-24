import SwiftUI

/// Playback ▸ Go to Time…: one field that takes `1:23:45`, `83:45`, `5025`, `1h23m` and, with a `+` or `-` in front, a jump from the playhead.
/// Return goes there (the video keeps playing or stays paused), Escape closes. The hint under the field is one line in a fixed place, so
/// nothing moves when it says the text is not a time.
struct GoToTimeSheet: View {
    @Bindable var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    /// What the hint says for the text typed so far: the examples, or that it is not a time.
    static func hint(invalid: Bool) -> String { invalid ? TimeExpression.invalidHint : TimeExpression.hint }

    private func go() {
        if model.goToTime(text) { dismiss() } else { invalid = true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Time")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            TextField("Time", text: $text)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { go() }
                .onChange(of: text) { _, _ in invalid = false }
                .frame(height: 24)
                .accessibilityLabel("Time to go to")
                .accessibilityHint(TimeExpression.hint)
            HStack(spacing: 6) {
                Image(systemName: invalid ? "exclamationmark.triangle.fill" : "info.circle").hdrSymbol()
                    .foregroundStyle(invalid ? .hdr(Color.orange) : .hdrWhite(0.6))
                    .accessibilityHidden(true)
                Text(Self.hint(invalid: invalid))
                    .font(.callout)
                    .foregroundStyle(invalid ? .hdr(Color.orange) : .hdrWhite(0.7))
                    .lineLimit(1)
                    .accessibilityLabel("Hint")
                    .accessibilityValue(Self.hint(invalid: invalid))
            }
            .frame(height: 18, alignment: .leading)
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Spacer(minLength: 0)
                Button("Go") { go() }
                    .keyboardShortcut(.defaultAction)
                    .frame(width: 90)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340, height: 160)
        .onAppear { focused = true }
    }
}

/// Playback ▸ Add Bookmark with Name…: a short name, offered as the chapter's title or the time. Same shape as Go to Time.
struct BookmarkNameSheet: View {
    @Bindable var model: PlayerModel
    /// False only in the whole-interface report, which draws the sheet with an empty field (the system draws the field's own text).
    var offersName = true
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    /// The bookmark is made at the moment the sheet opened (the video may be playing behind it).
    @State private var time = 0.0

    private func add() {
        model.addBookmark(named: text.isEmpty ? nil : text, at: time)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Bookmark")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            TextField("Name", text: $text)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { add() }
                .onChange(of: text) { _, new in if new.count > BookmarkList.nameLimit { text = String(new.prefix(BookmarkList.nameLimit)) } }
                .frame(height: 24)
                .accessibilityLabel("Bookmark name")
            HStack(spacing: 6) {
                Image(systemName: "bookmark").hdrSymbol()
                    .foregroundStyle(.hdrWhite(0.6))
                    .accessibilityHidden(true)
                Text("At \(TimeFormatting.clock(time, forceHours: true))")
                    .font(.callout)
                    .foregroundStyle(.hdrWhite(0.7))
                    .lineLimit(1)
            }
            .frame(height: 18, alignment: .leading)
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Spacer(minLength: 0)
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .frame(width: 90)
            }
        }
        .padding(20)
        .frame(width: 340, height: 160)
        .onAppear {
            time = model.displayTime
            if offersName { text = BookmarkList.defaultName(at: time, chapters: model.chapters) }
            focused = true
        }
    }
}
