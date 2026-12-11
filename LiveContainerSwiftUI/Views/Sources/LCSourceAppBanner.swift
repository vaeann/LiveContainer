//
//  LCSourceAppBanner.swift
//  LiveContainerSwiftUI
//
//  Split out of LCAltStoreSourcesView.swift (2026-11-26 refactor,
//  stage 4: pure move). The old per-source section header that
//  shared this file was deleted the same evening, when the
//  sources segment switched to filter chips + flat cards
//  (Ann 2026-11-26, second redesign round).
//

import Foundation
import SwiftUI
import UIKit

struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    /// The source's name rides on its own badge line
    /// under the app name — in EVERY list, single-source
    /// browsing included (Ann 2026-11-27: the badge used
    /// to be flat-lists-only because the chip already
    /// named the source, but the chip selection persists
    /// across visits and scrolls away with the content,
    /// leaving badgeless cards that read as a bug; one
    /// rule, no exceptions, won).
    let buttonState: LCSourceAppButtonState
    /// Re-asks for the button state whenever the detail
    /// page renders: the row's own button uses the value
    /// above (the list re-renders often enough), but the
    /// pushed detail page would otherwise keep the state
    /// from the moment it was opened.
    let liveState: () -> LCSourceAppButtonState
    let action: () -> Void
    let copyAction: () -> Void
    let ignoreAction: (() -> Void)?
    /// Lifts this version's ignore (Ann 2026-11-27);
    /// offered exactly when ignoreAction is not.
    let unignoreAction: (() -> Void)?
    let installVersionAction: (AltStoreSourceAppVersion) -> Void

    @AppStorage("dynamicColors") private var dynamicColors = true
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.displayScale) private var displayScale
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @State private var showDetail = false
    @State private var copied = false

    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        // Ours, not the source file's (Ann 2026-11-26):
        // MD5-of-bundle-id, see AltStoreSourceApp.lcCardColor.
        return app.lcCardColor
    }

    private var textColor: Color {
        _ = colorScheme == .dark // trigger refresh
        let color = dynamicColors ? primaryColor : Color("FontColor")
        return color.readableTextColor()
    }

    private var backgroundColor: Color {
        dynamicColors ? primaryColor.opacity(0.5) : Color("AppBannerBG")
    }

    // 第二行 = 更新日期（Ann 2026-11-26，四行版式）：只读
    // versions 的 date 标准字段。没有日期的行不占这一行。
    private var dateText: String? {
        guard let date = app.latestVersion?.releaseDate else { return nil }
        return Self.metadataDateFormatter.string(from: date)
    }

    // 卡片版式第三行 = 日期 · 大小（Ann 2026-11-26 第二轮）：
    // 版本号挪去按钮下面，这一行只剩日期和大小；两样都没有
    // 时回退 bundle ID（与旧版式无版本信息时的回退一致）。
    private var dateSizeText: String {
        var parts: [String] = []
        if let dateText {
            parts.append(dateText)
        }
        if let size = app.latestVersion?.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.isEmpty ? app.bundleIdentifier : parts.joined(separator: " · ")
    }

    private static let metadataDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private var subtitleText: String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        if let developer = app.developerName, !developer.isEmpty {
            return developer
        }
        return ""
    }

    @State private var cardSize: CGSize = .zero

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                card(opaque: false)
                    .contextMenu {
                        menuItems
                    } preview: {
                        previewCard
                    }
            } else {
                card(opaque: false)
                    .contextMenu {
                        menuItems
                    }
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .preference(key: LCSourceCardSizeKey.self, value: geo.size)
            }
        }
        .onPreferenceChange(LCSourceCardSizeKey.self) { cardSize = $0 }
        .onTapGesture {
            showDetail = true
        }
        .background {
            NavigationLink(isActive: $showDetail) {
                LCSourceAppDetailView(
                    app: app,
                    source: source,
                    stateProvider: liveState,
                    action: action,
                    copyAction: copyAction,
                    installVersionAction: installVersionAction
                )
            } label: {
                EmptyView()
            }
            .hidden()
        }
    }

    /// Long-press preview (Ann 2026-12-11, same fix as
    /// the app-list card): a true snapshot of the card —
    /// rendered to an image with ImageRenderer on an
    /// opaque background, then stretched 5pt wider on
    /// each side, exactly like the app card's snapshot
    /// frame — instead of the system snapshot of the
    /// translucent card, which let the dimming show
    /// through and changed the card color.
    @available(iOS 16.0, *)
    @ViewBuilder
    private var previewCard: some View {
        if cardSize.width > 0, let snapshot = snapshotImage {
            Image(uiImage: snapshot)
                .resizable()
                .frame(width: cardSize.width + 10, height: cardSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 22))
        } else {
            card(opaque: true, width: cardSize.width > 0 ? cardSize.width + 10 : nil)
        }
    }

    /// The card rendered off-screen at its laid-out size.
    /// The icon is taken synchronously from the cache
    /// (see card(snapshot:)): ImageRenderer never runs
    /// the icon view's load task, so the live icon view
    /// would render as its placeholder.
    @available(iOS 16.0, *)
    private var snapshotImage: UIImage? {
        let renderer = ImageRenderer(content:
            card(opaque: true, width: cardSize.width, snapshot: true)
                .environmentObject(downloadHelper)
                .environment(\.colorScheme, colorScheme)
        )
        renderer.scale = displayScale
        return renderer.uiImage
    }

    private func card(opaque: Bool, width: CGFloat? = nil, snapshot: Bool = false) -> some View {
        HStack {
            HStack(alignment: .center, spacing: 12) {
                Group {
                    if snapshot {
                        // Synchronous cache hit only — the
                        // snapshot cannot wait for the load
                        // task; a miss renders the same
                        // placeholder the live card shows
                        // before its icon lands.
                        if let url = app.iconURL,
                           let image = SourceIconCache.shared.cachedImage(for: url) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image("DefaultIcon")
                                .resizable()
                                .scaledToFill()
                        }
                    } else {
                        SourceIconView(url: app.iconURL)
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 56 * 0.2))
                cardTextStack
            }
            .allowsHitTesting(false)
            Spacer()
            // No download URL, no copy button (Ann
            // 2026-11-27 audit): it used to flash its
            // checkmark having copied nothing.
            if app.latestVersion?.downloadURL != nil {
                copyButton
            }
            // The version sits under the button (Ann
            // 2026-11-26, second round): it belongs to
            // the action — "GET, and this is the version
            // you get". Overlong versions truncate at
            // the column's width. The column hangs from
            // the BUTTON's centre, not its own (Ann
            // 2026-11-26, later): centred as a whole, the
            // button rode ~8pt above the copy button
            // beside it; aligned on the button, the pair
            // sits level and the version drops below.
            VStack(spacing: 4) {
                installButton
                if let version = app.latestVersion?.version {
                    Text(version)
                        .font(.system(size: 10))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                        .frame(width: 70)
                }
            }
            .alignmentGuide(VerticalAlignment.center) { _ in 16 }
        }
        .padding(12)
        .frame(width: width)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(opaque ? opaqueBackgroundColor : backgroundColor)
        }
        .contentShape(Rectangle())
    }

    private var opaqueBackgroundColor: Color {
        dynamicColors ? primaryColor : Color("AppBannerBG")
    }

    @ViewBuilder
    private var menuItems: some View {
        Button {
            showDetail = true
        } label: {
            Label("lc.sources.detail".loc, systemImage: "info.circle")
        }
        if let phase = downloadHelper.sourceInstallStates[app.bundleIdentifier] {
            if phase == .queued {
                Button {
                    NotificationCenter.default.post(name: NSNotification.InstallPrioritizeJobNotification, object: app.bundleIdentifier)
                } label: {
                    Label("lc.sources.action.prioritize".loc, systemImage: "arrow.up.to.line")
                }
            }
            if phase == .queued || phase == .downloading {
                Button(role: .destructive) {
                    let bundleID = app.bundleIdentifier
                    lcConfirmCancelDownload {
                        NotificationCenter.default.post(name: NSNotification.InstallCancelJobNotification, object: bundleID)
                    }
                } label: {
                    Label("lc.sources.action.cancelDownload".loc, systemImage: "xmark.circle")
                }
            }
        }
        if let ignoreAction {
            Button {
                ignoreAction()
            } label: {
                Label("lc.sources.ignoreVersion".loc, systemImage: "bell.slash")
            }
        }
        if let unignoreAction {
            Button {
                unignoreAction()
            } label: {
                Label("lc.sources.action.unignore".loc, systemImage: "bell")
            }
        }
    }

    // MARK: - Pieces

    private var copyButton: some View {
        Button {
            copyAction()
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 14))
                .foregroundColor(textColor)
                .frame(width: 28, height: 32)
        }
        .buttonStyle(.plain)
    }

    private var installButton: some View {
        LCSourceInstallButton(
            app: app,
            buttonState: buttonState,
            tint: dynamicColors ? primaryColor : Color("FontColor"),
            action: action
        )
    }

    private var sourceTag: some View {
        // The badge wears the source's own assigned color
        // as a SOLID fill (Ann 2026-11-27, her pick over a
        // neutral chip and a deepened light fill): the
        // earlier light fill + full-strength text was
        // mixed for the manage sheet's neutral ground and
        // washed out on the cards' tinted wash whenever
        // the badge and card hues came close. A solid fill
        // carries its own contrast — the text is black or
        // white by the fill's own luminance — so the
        // badge reads the same on every card color, and
        // the source keeps its full color identity.
        let fill = source.badgeColor ?? Color.primary
        return Text(source.name)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(Self.badgeTextColor(for: fill))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(fill))
    }

    /// Black on luminous fills, white on the rest — the
    /// badge palette (twelve hues at saturation 0.62,
    /// lightness 0.42) splits cleanly at this line: the
    /// golds and greens take black, the blues, purples
    /// and reds take white.
    private static func badgeTextColor(for color: Color) -> Color {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return luminance > 0.45 ? .black : .white
    }

    private var betaBadge: some View {
        Text("lc.sources.badge.beta".loc.uppercased())
            .font(.system(size: 9, weight: .heavy))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange))
    }

    /// The text stack (Ann 2026-11-26 second round; the
    /// updates segment aligned to this same card later
    /// that day, retiring the original roomier stack):
    /// name + beta / source badge alone / date · size —
    /// or the install status in that line's place /
    /// intro. Squeezed (spacing 3, name 15) to sit with
    /// the fixed 56pt icon; the version moved under the
    /// install button.
    private var cardTextStack: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(app.name)
                    .font(.system(size: 15)).bold()
                    .lineLimit(1)
                if app.isBeta {
                    betaBadge
                }
            }
            sourceTag
            if let phase = downloadHelper.sourceInstallStates[app.bundleIdentifier] {
                Text(lcSourceInstallStatusText(phase: phase, bundleID: app.bundleIdentifier, helper: downloadHelper))
                    .font(.system(size: 12))
                    .foregroundColor(textColor)
                    .lineLimit(1)
            } else {
                Text(dateSizeText)
                    .font(.system(size: 12))
                    .foregroundColor(textColor)
                    .lineLimit(1)
            }
            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundColor(textColor)
                    .lineLimit(1)
            }
        }
    }
}

/// Reports the source card's laid-out size so the
/// long-press snapshot can be rendered at that size
/// and shown 5pt wider on each side (see previewCard
/// above).
private struct LCSourceCardSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        value = CGSize(width: max(value.width, next.width),
                       height: max(value.height, next.height))
    }
}
