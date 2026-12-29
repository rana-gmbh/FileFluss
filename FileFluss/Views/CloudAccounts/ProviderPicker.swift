import SwiftUI
import FileFlussCore

/// The left side of the Add Cloud Account window: a search field and the
/// sections, like the page list of the Settings window.
struct ProviderSectionList: View {
    /// Nil while a search shows services from every section.
    let selection: ProviderSection?
    @Binding var searchText: String
    @FocusState.Binding var isSearchFocused: Bool
    let select: (ProviderSection) -> Void
    let submitSearch: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 2) {
            LText("Add Cloud Account")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.ink.ui)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.bottom, 12)
                .accessibilityAddTraits(.isHeader)
            searchField
                .padding(.bottom, 10)
            ForEach(ProviderSection.allCases) { section in
                PageListButton(
                    title: section.title,
                    systemImage: section.systemImage,
                    count: section.providers.count,
                    isSelected: section == selection
                ) { select(section) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 20)
        .frame(width: 220)
        .frame(maxHeight: .infinity)
        .background(palette.sidebar.ui)
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
                .accessibilityHidden(true)
            TextField(L10n.text("Find a service"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(palette.ink.ui)
                .focused($isSearchFocused)
                .onSubmit(submitSearch)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Label(L10n.text("Clear search"), systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.muted.ui)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(palette.control.ui, in: shape)
        .overlay {
            shape.strokeBorder(isSearchFocused ? palette.accent.ui : palette.line.ui, lineWidth: isSearchFocused ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .onTapGesture { isSearchFocused = true }
    }
}

/// The services of a section, or those a search found.
struct ProviderList: View {
    let title: String
    let providers: [CloudProviderType]
    /// Cards that say what each service is, for a section with few of them.
    let describesProviders: Bool
    /// Services with an account already. They can have more than one.
    let connected: Set<CloudProviderType>
    let choose: (CloudProviderType) -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(palette.ink.ui)
                    .accessibilityAddTraits(.isHeader)
                if describesProviders {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 2), spacing: 12) {
                        ForEach(providers) { provider in
                            button(for: provider) { card(for: provider) }
                        }
                    }
                } else {
                    // Six columns in the window's ideal size, also beside a
                    // scroll bar that is always shown.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
                        ForEach(providers) { provider in
                            button(for: provider) { tile(for: provider) }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func button(for provider: CloudProviderType, @ViewBuilder label: () -> some View) -> some View {
        let isConnected = connected.contains(provider)
        return Button { choose(provider) } label: {
            label()
                .overlay(alignment: .topTrailing) {
                    if isConnected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(palette.window.ui, palette.good.ui)
                            .padding(7)
                    }
                }
        }
        .buttonStyle(ProviderTileStyle())
        .help(isConnected ? L10n.text("Connected") : "")
        .accessibilityLabel(provider.displayName)
        .accessibilityValue(isConnected ? L10n.text("Connected") : "")
        .accessibilityHint(provider.summary ?? "")
    }

    private func tile(for provider: CloudProviderType) -> some View {
        let label = RemarkedLabel(provider.displayName)
        return VStack(spacing: 9) {
            ProviderLogo(provider: provider, height: 38)
            VStack(spacing: 1) {
                Text(label.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.ink.ui)
                    .lineLimit(label.remark == nil ? 2 : 1)
                if let remark = label.remark {
                    Text(remark)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.muted.ui)
                        .lineLimit(1)
                }
            }
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.75)
            Spacer(minLength: 0)
        }
        .padding(.top, 14)
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity)
        .frame(height: 100)
    }

    private func card(for provider: CloudProviderType) -> some View {
        HStack(spacing: 14) {
            ProviderLogo(provider: provider, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink.ui)
                if let summary = provider.summary {
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.muted.ui)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 92)
    }
}

/// A bordered tile that lights up under the cursor.
private struct ProviderTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Tile(isPressed: configuration.isPressed) { configuration.label }
    }

    private struct Tile<Label: View>: View {
        let isPressed: Bool
        @ViewBuilder let label: Label
        @State private var isHovered = false
        @Environment(\.palette) private var palette
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            label
                .background {
                    ZStack {
                        shape.fill(colorScheme == .dark ? palette.sidebar.ui : palette.panel.ui)
                        if isHovered || isPressed {
                            shape.fill(palette.accent.ui.opacity(isPressed ? 0.12 : 0.05))
                        }
                    }
                }
                .overlay { shape.strokeBorder(isHovered ? palette.accent.ui : palette.line.ui) }
                .contentShape(shape)
                // Keeps the logos' blending inside the tile.
                .compositingGroup()
                .onHover { isHovered = $0 }
        }
    }
}
