import SwiftUI
import AppKit
import CoreSupervisor

// MARK: - Status Indicator

struct ConnectionStatusDot: View {
    let phase: CorePhase
    let size: CGFloat

    @State private var pulsing = false

    init(phase: CorePhase, size: CGFloat = 9) {
        self.phase = phase
        self.size = size
    }

    private var color: Color {
        switch phase {
        case .connected: return .green
        case .starting, .stopping: return .orange
        case .failed: return .red
        case .idle: return Color.secondary.opacity(0.45)
        }
    }

    private var isTransitional: Bool {
        if case .starting = phase { return true }
        if case .stopping = phase { return true }
        return false
    }

    var body: some View {
        ZStack {
            if isTransitional {
                Circle()
                    .fill(color.opacity(0.28))
                    .frame(width: size * 2.1, height: size * 2.1)
                    .scaleEffect(pulsing ? 1.15 : 0.72)
                    .opacity(pulsing ? 0.15 : 0.75)
                    .animation(.easeOut(duration: 0.95).repeatForever(autoreverses: false), value: pulsing)
                    .onAppear { pulsing = true }
                    .onDisappear { pulsing = false }
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 1.6, height: size * 1.6)
        .accessibilityHidden(true)
    }
}

// MARK: - Compact Capture Toggle Chip

struct CaptureToggleChip: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    let isBusy: Bool
    let accent: Color
    let badgeText: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: systemImage)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(isOn ? accent : .secondary)
                }

                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isOn ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 2)

                if let badgeText, !isOn {
                    Text(badgeText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .font(.callout)
                        .foregroundStyle(isOn ? accent : Color.secondary.opacity(0.35))
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isOn ? accent.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isOn ? accent.opacity(0.4) : Color(nsColor: .separatorColor).opacity(0.6),
                        lineWidth: 1
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .animation(.easeOut(duration: 0.16), value: isOn)
    }
}

// MARK: - Inline Feedback Strip (Fits cleanly inside Popover & Utility Window)

struct CompactFeedbackBar: View {
    let item: FeedbackItem
    let onDismiss: () -> Void

    private var iconName: String {
        switch item.kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch item.kind {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(tint)
                .font(.caption)

            Text(item.text)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)

            Spacer(minLength: 4)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(tint.opacity(0.10))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

// MARK: - Badges

struct LatencyBadge: View {
    let value: Int?

    private var labelText: String {
        guard let value else { return "—" }
        if value > 0 { return "\(value) ms" }
        return value == -1 ? "超时" : "失败"
    }

    private var tint: Color {
        guard let value else { return .secondary }
        if value <= 0 { return .red }
        if value < 150 { return .green }
        if value < 380 { return .orange }
        return .red
    }

    var body: some View {
        Text(labelText)
            .font(.caption.monospacedDigit().weight((value ?? 0) > 0 ? .medium : .regular))
            .foregroundStyle(value == nil ? Color.secondary.opacity(0.6) : tint)
            .padding(.horizontal, value == nil ? 0 : 6)
            .padding(.vertical, 2)
            .background {
                if value != nil {
                    Capsule().fill(tint.opacity(0.11))
                }
            }
            .frame(minWidth: 54, alignment: .trailing)
    }
}

struct ProtocolBadge: View {
    let type: String

    var body: some View {
        Text(type.uppercased())
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.secondary.opacity(0.11), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

struct StatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Native Code Editor (Smart quotes / dashes / spellcheck disabled)

struct CodeTextView: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true

        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false

        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? NSTextView else { return }
        guard !textView.hasMarkedText(), textView.string != text else { return }

        let selected = textView.selectedRanges
        let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
        context.coordinator.isUpdatingFromSwiftUI = true
        defer { context.coordinator.isUpdatingFromSwiftUI = false }

        textView.breakUndoCoalescing()
        if textView.shouldChangeText(in: fullRange, replacementString: text) {
            textView.replaceCharacters(in: fullRange, with: text)
            textView.didChangeText()
        } else {
            textView.string = text
            context.coordinator.undoManager.removeAllActions()
        }

        let maxLength = (textView.string as NSString).length
        let clamped = selected.map { value -> NSValue in
            let range = value.rangeValue
            let location = min(range.location, maxLength)
            let length = min(range.length, maxLength - location)
            return NSValue(range: NSRange(location: location, length: length))
        }
        if !clamped.isEmpty {
            textView.selectedRanges = clamped
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        let undoManager = UndoManager()
        var isUpdatingFromSwiftUI = false

        init(text: Binding<String>) {
            self.text = text
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            undoManager
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI,
                  let textView = notification.object as? NSTextView else { return }
            if text.wrappedValue != textView.string {
                text.wrappedValue = textView.string
            }
        }
    }
}
