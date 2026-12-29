import SwiftUI
import FileFlussCore

/// The sections of the Add Cloud Account window.
enum ProviderSection: CaseIterable, Identifiable {
    case cloudStorage, nas, protocols, codeAndDevices

    var id: Self { self }

    var title: String {
        switch self {
        case .cloudStorage: return L10n.text("Cloud Storage")
        case .nas: return L10n.text("NAS")
        case .protocols: return L10n.text("Other Protocols")
        case .codeAndDevices: return L10n.text("Code & Devices")
        }
    }

    var systemImage: String {
        switch self {
        case .cloudStorage: return "cloud"
        case .nas: return "externaldrive.connected.to.line.below"
        case .protocols: return "terminal"
        case .codeAndDevices: return "camera"
        }
    }

    init(of provider: CloudProviderType) {
        switch provider {
        case .asustor, .qnap, .synologyDrive, .ugreen:
            self = .nas
        case .ftp, .s3, .s3Compatible, .sftp, .webDAV, .wordpress:
            self = .protocols
        case .github, .gopro:
            self = .codeAndDevices
        case .box, .cloud115, .drime, .dropbox, .filen, .gmxCloud, .googleDrive, .googleDrivePicker, .iCloud, .idrive,
             .internxt, .jottacloud, .kDrive, .koofr, .mega, .nextCloud, .oneDrive, .pCloud, .seafile, .synologyC2,
             .telegram, .terabox:
            self = .cloudStorage
        }
    }

    /// The section's services, by name.
    var providers: [CloudProviderType] {
        CloudProviderType.allCases.filter { ProviderSection(of: $0) == self }.sortedByName()
    }
}

extension CloudProviderType {
    /// What the service is or what it needs, where the name alone doesn't
    /// say. Nil for the cloud storage services, which people know by name.
    var summary: String? {
        switch self {
        case .asustor: return L10n.text("With your ADM account, over WebDAV")
        case .qnap: return L10n.text("With your QTS account")
        case .synologyDrive: return L10n.text("With your DSM account, also over QuickConnect")
        case .ugreen: return L10n.text("With your UGOS account, over WebDAV")
        case .ftp: return L10n.text("Plain FTP, or encrypted with FTPS")
        case .s3: return L10n.text("Buckets at Amazon, with an access key")
        case .s3Compatible: return L10n.text("Such as Hetzner, MinIO, Wasabi, Backblaze B2 or Cloudflare R2")
        case .sftp: return L10n.text("Servers over SSH, with a password or a key")
        case .webDAV: return L10n.text("Any server that offers WebDAV")
        case .wordpress: return L10n.text("Your website, with an application password")
        case .github: return L10n.text("Browse repositories and copy files out, read-only")
        case .gopro: return L10n.text("Over USB, the camera's Wi-Fi or your home network")
        default: return nil
        }
    }

    /// The services whose name or summary contains the text, by name.
    static func matching(_ text: String) -> [CloudProviderType] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return allCases.filter {
            $0.displayName.localizedStandardContains(text) || $0.summary?.localizedStandardContains(text) == true
        }.sortedByName()
    }

    /// How wide the logo is drawn on a tile, in points. The artwork fills its
    /// canvas to very different degrees, and wordmarks need more room than
    /// symbols; with these widths all logos look about equally large.
    fileprivate var logoWidth: CGFloat {
        switch self {
        case .cloud115, .box, .drime, .github, .mega, .nextCloud, .telegram, .terabox: return 34
        case .dropbox, .googleDrive, .googleDrivePicker, .kDrive, .s3, .synologyDrive, .ugreen, .wordpress: return 36
        case .idrive, .pCloud: return 38
        case .filen: return 40
        case .asustor, .qnap: return 42
        case .s3Compatible: return 44
        case .iCloud, .koofr: return 48
        case .oneDrive, .seafile: return 50
        case .jottacloud: return 54
        case .gmxCloud: return 62
        case .gopro, .internxt, .synologyC2: return 76
        case .ftp: return 84
        case .webDAV: return 96
        case .sftp: return 100
        }
    }

    /// The width of the light plate a logo stands on in dark mode, for logos
    /// with black or dark blue lettering. Nil for those that need none.
    fileprivate var logoPlateWidth: CGFloat? {
        switch self {
        case .filen, .github, .jottacloud: return 44
        case .pCloud: return 46
        case .s3Compatible: return 54
        case .ftp, .sftp: return 60
        case .gmxCloud: return 70
        case .webDAV: return 72
        case .gopro, .internxt, .synologyC2: return 78
        default: return nil
        }
    }
}

private extension Array where Element == CloudProviderType {
    func sortedByName() -> [CloudProviderType] {
        sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
}

/// A service's logo without a frame around it, for the Add Cloud Account
/// window. `CloudProviderIcon` is the small square one used everywhere else.
struct ProviderLogo: View {
    let provider: CloudProviderType
    let height: CGFloat
    var scale: CGFloat = 1
    @Environment(\.colorScheme) private var colorScheme

    private static let width: CGFloat = 78

    var body: some View {
        let plate = colorScheme == .dark ? provider.logoPlateWidth.map { $0 * scale } : nil
        ZStack {
            if let plate {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(white: 0.93))
                    .frame(width: plate)
            }
            if let asset = provider.logoAssetName {
                Image(asset)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: provider.logoWidth * scale)
                    // Some logos bring a white background along. It takes on
                    // the colour of whatever light surface is behind it.
                    .blendMode(plate != nil || colorScheme == .light ? .multiply : .normal)
            }
        }
        .frame(width: Self.width * scale, height: height)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// A label such as "Server URL (e.g. https://…)" as the two things it says:
/// what belongs here, and the remark in brackets. Translations into Chinese
/// use full-width brackets.
struct RemarkedLabel: Equatable {
    let name: String
    let remark: String?

    init(_ text: String) {
        guard let end = text.last, end == ")" || end == "）",
              let start = text.firstIndex(where: { $0 == "(" || $0 == "（" }) else {
            name = text
            remark = nil
            return
        }
        let before = text[..<start].trimmingCharacters(in: .whitespaces)
        let inside = text[text.index(after: start)...].dropLast().trimmingCharacters(in: .whitespaces)
        guard !before.isEmpty, !inside.isEmpty else {
            name = text
            remark = nil
            return
        }
        name = before
        remark = inside
    }
}
