import SwiftUI
import FileFlussCore

// The small controls the three main window layouts share. They take their
// colours from the `palette` in the environment, so the same control looks
// right in each layout.

/// A row or column of exclusive choices, one of them raised.
struct SegmentedSwitch<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        /// Shown instead of the title, which then becomes the tooltip.
        var icon: Image?
        /// What the choice means, below the title in the tooltip.
        var detail: String?
        var id: Value { value }
    }

    let options: [Option]
    @Binding var selection: Value
    var axis: Axis = .horizontal
    /// Whether the segments share the width on offer.
    var fills = false
    /// The chosen segment in the accent colour, for a switch that says which
    /// panel something acts on.
    var prominent = false
    @Environment(\.palette) private var palette

    var body: some View {
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))
        layout {
            ForEach(options) { option in
                segment(option)
            }
        }
        .padding(2)
        .background(palette.segment.ui, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func segment(_ option: Option) -> some View {
        let isOn = option.value == selection
        return Button {
            selection = option.value
        } label: {
            Group {
                if let icon = option.icon {
                    icon.font(.system(size: 12, weight: .medium))
                } else {
                    Text(option.title).font(.system(size: 12.5, weight: isOn ? .semibold : .regular)).lineLimit(1)
                }
            }
            .foregroundStyle(isOn ? (prominent ? palette.onButton.ui : palette.ink.ui) : palette.muted.ui)
            .padding(.horizontal, option.icon == nil ? 10 : 7)
            .frame(height: 24)
            .frame(maxWidth: fills || axis == .vertical ? .infinity : nil)
            .background {
                if isOn {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(prominent ? palette.button.ui : palette.segmentOn.ui)
                        .shadow(color: .black.opacity(prominent ? 0 : 0.14), radius: 1, y: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(option.icon == nil ? "" : [option.title, option.detail].compactMap(\.self).joined(separator: "\n"))
        .accessibilityLabel(option.title)
        .accessibilityHint(option.detail ?? "")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// What a drop does: ask, copy or move. Replaces the former Copy Mode and
/// Move Mode buttons, which could only ever exclude each other.
struct OnDropSwitch: View {
    @Binding var selection: DragDropMode
    var axis: Axis = .horizontal
    @Environment(\.palette) private var palette

    var body: some View {
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(spacing: 6))
        layout {
            LText("On drop")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
                .lineLimit(1)
                .fixedSize()
            SegmentedSwitch(
                options: [
                    .init(value: DragDropMode.ask, title: L10n.text("Ask")),
                    .init(value: DragDropMode.copy, title: L10n.text("Copy")),
                    .init(value: DragDropMode.move, title: L10n.text("Move")),
                ],
                selection: $selection,
                axis: axis
            )
        }
        .help(L10n.text("Choose whether a drop asks first, always copies or always moves"))
    }
}

/// The same choice as a plain picker, for menus.
struct OnDropPicker: View {
    @Binding var selection: DragDropMode

    var body: some View {
        Picker(L10n.text("On drop"), selection: $selection) {
            Text(L10n.text("Ask")).tag(DragDropMode.ask)
            Text(L10n.text("Copy")).tag(DragDropMode.copy)
            Text(L10n.text("Move")).tag(DragDropMode.move)
        }
    }
}

/// Icon-only button of a toolbar or panel header.
struct LayoutIconButtonStyle: ButtonStyle {
    var isOn = false
    var size = CGSize(width: 30, height: 28)
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HoverFill(isOn: isOn, isPressed: configuration.isPressed) {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 14))
                .foregroundStyle(isOn ? palette.accent.ui : palette.muted.ui)
                .opacity(isEnabled ? 1 : 0.4)
                .frame(width: size.width, height: size.height)
        }
    }
}

/// Button with icon and text on a bordered, light fill; `prominent` for the
/// main action.
struct LayoutButtonStyle: ButtonStyle {
    var prominent = false
    var destructive = false
    var height: CGFloat = 28
    var fills = false
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .labelStyle(LayoutLabelStyle(iconColor: prominent ? palette.onButton.ui : palette.accent.ui))
            .font(.system(size: 13, weight: prominent ? .semibold : .medium))
            .lineLimit(1)
            .foregroundStyle(destructive ? LayoutPalette.danger.ui : prominent ? palette.onButton.ui : palette.ink.ui)
            .padding(.horizontal, 11)
            .frame(height: height)
            .frame(maxWidth: fills ? .infinity : nil)
            .background(prominent ? palette.button.ui : palette.control.ui, in: shape)
            .overlay { shape.strokeBorder(prominent ? .clear : palette.line.ui) }
            .overlay { if configuration.isPressed { shape.fill(.black.opacity(0.1)) } }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(shape)
    }
}

/// Icon and title side by side. Without it a toolbar shows the icon alone.
private struct LayoutLabelStyle: LabelStyle {
    let iconColor: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.foregroundStyle(iconColor)
            configuration.title
        }
    }
}

/// Text-only button, such as Details or Clear Finished.
struct LayoutTextButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5))
            .foregroundStyle(configuration.isPressed ? palette.ink.ui : palette.muted.ui)
            .contentShape(Rectangle())
    }
}

/// Lights up under the cursor.
private struct HoverFill<Content: View>: View {
    let isOn: Bool
    let isPressed: Bool
    @ViewBuilder let content: Content
    @State private var isHovered = false
    @Environment(\.palette) private var palette

    var body: some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.ink.ui.opacity(isPressed ? 0.14 : isHovered ? 0.07 : isOn ? 0.06 : 0))
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// Looks like a search field and opens the search window.
struct SearchFieldButton: View {
    let title: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            openWindow(id: "search")
        } label: {
            // Has to be a `Label`: the toolbar takes the item's name from it.
            // macOS leaves an item without a name out of the menu behind the
            // toolbar's arrow (»), and shows no arrow if that menu is empty.
            Label(title, systemImage: "magnifyingglass")
        }
        .buttonStyle(SearchFieldButtonStyle())
        .help(L10n.text("Search all sources (⌘F)"))
    }
}

/// Draws a button as a search field, with the shortcut at its end.
private struct SearchFieldButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 7) {
            configuration.label.labelStyle(SearchFieldLabelStyle())
            if let shortcut = KeyboardShortcutManager.shared.binding(for: .openSearch) {
                Text(shortcut.displayString).font(.system(size: 11.5))
            }
        }
        .foregroundStyle(palette.muted.ui)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(palette.panel.ui, in: shape)
        .overlay { shape.strokeBorder(palette.line.ui) }
        .contentShape(shape)
        .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct SearchFieldLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.font(.system(size: 12))
            // Not a `Spacer`: with one inside, macOS takes the toolbar
            // item for empty space and leaves it out.
            configuration.title.font(.system(size: 13)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Thin progress or usage bar.
struct MeterBar: View {
    let fraction: Double
    var color: Color?
    var height: CGFloat = 4
    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(palette.track.ui)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(color ?? palette.progress.ui)
                        .frame(width: geometry.size.width * max(0, min(1, fraction)))
                }
                .clipShape(Capsule())
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
