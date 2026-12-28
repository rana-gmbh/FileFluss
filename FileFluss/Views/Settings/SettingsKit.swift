import SwiftUI
import FileFlussCore

// What the pages of the Settings window are made of. The window has the
// Traditional layout's colours whatever layout the main window has: it is a
// place of its own, and would otherwise change its look while the user tries
// out the layouts in it.

/// One page: a title with room for a button beside it, the groups, and
/// optionally a bar that stays at the foot of the window.
struct SettingsPage<Accessory: View, Content: View, Footer: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer
    @Environment(\.palette) private var palette

    /// Beyond this, lines get too long to read and controls too far from
    /// their names.
    private static var maxContentWidth: CGFloat { 760 }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(spacing: 12) {
                        Text(title)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(palette.ink.ui)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        accessory
                    }
                    .frame(height: 28)
                    content
                }
                .frame(maxWidth: Self.maxContentWidth, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.top, 18)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.panel.ui)
    }
}

extension SettingsPage where Footer == EmptyView {
    init(title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.init(title: title, accessory: accessory, content: content, footer: { EmptyView() })
    }
}

extension SettingsPage where Accessory == EmptyView, Footer == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, accessory: { EmptyView() }, content: content, footer: { EmptyView() })
    }
}

/// A titled card of rows, with explanations below it.
struct SettingsGroup<Accessory: View, Content: View>: View {
    var title: String?
    var captions: [String] = []
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.ink.ui)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    accessory
                }
            }
            SettingsCard { content }
            ForEach(captions, id: \.self) { SettingsCaption(text: $0) }
        }
    }
}

extension SettingsGroup where Accessory == EmptyView {
    init(title: String? = nil, captions: [String] = [], @ViewBuilder content: () -> Content) {
        self.init(title: title, captions: captions, accessory: { EmptyView() }, content: content)
    }
}

/// The border around a group's rows.
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(spacing: 0) { content }
            .clipShape(shape)
            .overlay { shape.strokeBorder(palette.line.ui).allowsHitTesting(false) }
    }
}

struct SettingsCaption: View {
    let text: String
    @Environment(\.palette) private var palette

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(palette.muted.ui)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 2)
    }
}

extension View {
    /// Makes a view one row of a `SettingsCard`. The line above the first row
    /// coincides with the card's border.
    func settingsRow(minHeight: CGFloat = 44) -> some View {
        modifier(SettingsRowFrame(minHeight: minHeight))
    }
}

private struct SettingsRowFrame: ViewModifier {
    let minHeight: CGFloat
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(palette.ink.ui)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .overlay(alignment: .top) { LayoutDivider() }
    }
}

/// A setting's name, what it means, and its control at the far end.
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var control: Control
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.muted.ui)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            control
        }
        .settingsRow()
    }
}

/// An on/off setting. A click on its name switches it too.
struct SettingsToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
        .opacity(isEnabled ? 1 : 0.5)
    }
}

/// A path between a name and its buttons, shortened in the middle.
struct SettingsPathRow<Buttons: View>: View {
    let title: String
    let path: String
    @ViewBuilder var buttons: Buttons
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)
            Text(path)
                .foregroundStyle(palette.muted.ui)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            Spacer(minLength: 8)
            buttons.buttonStyle(LayoutButtonStyle())
        }
        .settingsRow()
    }
}

/// An entry of a page list, such as the one of the Settings window.
struct PageListButton: View {
    let title: String
    let systemImage: String
    /// How many things the page has, at the far end.
    var count: Int?
    let isSelected: Bool
    let select: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: select) {
            HStack(spacing: 11) {
                Image(systemName: systemImage)
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? palette.accent.ui : palette.muted.ui)
                    .frame(width: 20)
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.ink.ui)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let count {
                        Text(count, format: .number)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(palette.muted.ui)
                    }
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.sidebarSelection.ui)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
