import SwiftUI
import AppKit
import FileFlussCore

// What the sign-in forms are made of. The Add Cloud Account window shows its
// fields as rows of a card, each with its name beside it; the Edit Account
// sheet shows the plain fields it always had. The forms the two share are
// written once and take the look of the window they are in.

extension EnvironmentValues {
    /// Whether sign-in fields are the rows of a card.
    @Entry var signInFieldsAreRows = false
}

/// The fields of a form.
struct SignInCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.signInFieldsAreRows) private var areRows

    var body: some View {
        if areRows {
            SettingsCard { content }
        } else {
            VStack(spacing: 12) { content }
        }
    }
}

/// A text field. What the title says in brackets, usually an example, is the
/// placeholder.
struct SignInField: View {
    let title: String
    @Binding var text: String
    var isSecure = false
    /// Takes the keyboard when the form appears, so that typing right after
    /// choosing a service doesn't go on in the search field.
    var isFirst = false
    @FocusState private var isFocused: Bool
    @Environment(\.signInFieldsAreRows) private var areRows

    init(_ title: String, text: Binding<String>, isSecure: Bool = false, isFirst: Bool = false) {
        self.title = title
        _text = text
        self.isSecure = isSecure
        self.isFirst = isFirst
    }

    var body: some View {
        if areRows {
            let label = RemarkedLabel(title)
            HStack(spacing: 16) {
                Text(label.name)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 176, alignment: .leading)
                    .accessibilityHidden(true)
                field(placeholder: label.remark ?? "")
                    // Where the remark is longer than the field.
                    .help(label.remark ?? "")
                    .focused($isFocused)
                    .task { if isFirst { isFocused = true } }
            }
            .settingsRow()
        } else {
            field(placeholder: title)
        }
    }

    @ViewBuilder
    private func field(placeholder: String) -> some View {
        Group {
            if isSecure {
                SecureField(title, text: $text, prompt: Text(placeholder))
            } else {
                TextField(title, text: $text, prompt: Text(placeholder))
            }
        }
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
    }
}

/// An on/off choice of a form.
struct SignInToggle: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.signInFieldsAreRows) private var areRows

    var body: some View {
        if areRows {
            SettingsToggle(title: title, isOn: $isOn)
        } else {
            Toggle(title, isOn: $isOn)
        }
    }
}

/// What to do, above the fields.
struct SignInNote: View {
    let text: String
    @Environment(\.signInFieldsAreRows) private var areRows
    @Environment(\.palette) private var palette

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(areRows ? .system(size: 13) : .caption)
            .foregroundStyle(areRows ? AnyShapeStyle(palette.muted.ui) : AnyShapeStyle(.secondary))
            .lineSpacing(areRows ? 2 : 0)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: areRows ? 480 : nil)
    }
}

/// An explanation below the fields.
struct SignInFootnote: View {
    let text: String
    @Environment(\.signInFieldsAreRows) private var areRows

    init(_ text: String) { self.text = text }

    var body: some View {
        if areRows {
            SettingsCaption(text: text)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            SignInNote(text)
        }
    }
}

/// Opens the page where a service hands out what the form asks for.
struct SignInLink: View {
    let title: String
    let url: URL
    @Environment(\.signInFieldsAreRows) private var areRows

    init(_ title: String, _ url: URL) {
        self.title = title
        self.url = url
    }

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            Label(title, systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.link)
        .font(areRows ? .system(size: 13) : .caption)
    }
}

/// A sign-in that happens somewhere else: what will happen, and, once it is
/// under way, that FileFluss is waiting for it.
struct SignInElsewhere: View {
    let isWaiting: Bool
    var waiting = L10n.text("Waiting for sign-in in browser…")
    let explanation: String

    var body: some View {
        if isWaiting {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                SignInNote(waiting)
            }
        } else {
            SignInNote(explanation)
        }
    }
}
