// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import SwiftUI

enum Palette {
    static let bgTop = Color(red: 0.055, green: 0.065, blue: 0.095)
    static let bgBottom = Color(red: 0.030, green: 0.036, blue: 0.058)
    static let surface = Color.white.opacity(0.045)
    static let surfaceHover = Color.white.opacity(0.085)
    static let border = Color.white.opacity(0.09)
    static let text = Color(red: 0.93, green: 0.94, blue: 0.96)
    static let textDim = Color(red: 0.62, green: 0.65, blue: 0.72)
    static let accent = Color(red: 1.0, green: 0.65, blue: 0.0)      // ZeroTier orange
    static let ok = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let warn = Color(red: 1.0, green: 0.84, blue: 0.04)
    static let danger = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let info = Color(red: 0.04, green: 0.52, blue: 1.0)
    static let scrim = Color(red: 0.016, green: 0.020, blue: 0.038).opacity(0.78)
    static let zoomSurface = Color(red: 0.085, green: 0.095, blue: 0.135)
    static let toastSurface = Color(red: 0.070, green: 0.085, blue: 0.120)

    static func color(_ accent: TileAccent) -> Color {
        switch accent {
        case .neutral: return textDim
        case .accent: return self.accent
        case .ok: return ok
        case .warn: return warn
        case .danger: return danger
        case .info: return info
        }
    }

    static func connectingColor(_ phase: Double) -> Color {
        let t = max(0, min(1, phase))
        return Color(red: 0.04 + 0.96 * t, green: 0.52 + 0.13 * t, blue: 1.0 - t)
    }
}

private struct TileFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Ideal width per text line ("<line>.ideal") plus the text column's available width ("avail");
/// a line is cut when its ideal exceeds the available width.
private struct TextWidthKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Whether each grid tile has any truncated line. Reported only by non-zoomed tiles so a
/// zoomed instance (which shows full text) never clobbers the grid's entry for the same id.
private struct TileTruncationKey: PreferenceKey {
    static var defaultValue: [String: Bool] = [:]
    static func reduce(value: inout [String: Bool], nextValue: () -> [String: Bool]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Ideal height of the detail-bar subtitle, so the bar hugs short text and scrolls past a cap.
private struct DetailSubtitleHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct PanelRootView: View {
    /// Test seams read by the hermetic self-test. The offscreen NSView subtree exposes neither
    /// SwiftUI accessibility identifiers nor `.help` tooltips, so the truncation map and the
    /// detail-bar tile id are published here for runtime assertions.
    @MainActor static var debugTruncation: [String: Bool] = [:]
    @MainActor static var debugDetailBarID: String?
    @MainActor static var debugTileFrames: [String: CGRect] = [:]

    @ObservedObject var model: AppModel
    @FocusState private var inputFocused: Bool
    @State private var tileFrames: [String: CGRect] = [:]
    @State private var tileTruncation: [String: Bool] = [:]
    @State private var detailSubtitleHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            inputField
            Divider().overlay(Palette.border)
            content
            detailBar
            Divider().overlay(Palette.border)
            footer
        }
        .frame(width: 720, height: 520)
        .background(
            LinearGradient(colors: [Palette.bgTop, Palette.bgBottom],
                           startPoint: .top, endPoint: .bottom))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.border, lineWidth: 1))
        .coordinateSpace(name: "panel")
        .onPreferenceChange(TileFramesKey.self) { tileFrames = $0
            Self.debugTileFrames = $0
        }
        .onPreferenceChange(TileTruncationKey.self) { tileTruncation = $0
            Self.debugTruncation = $0
        }
        .overlay { zoomOverlay }
        .overlay { connectingOverlayView }
        .overlay { confirmationOverlayView }
        .overlay { joinDialogOverlayView }
        .overlay(alignment: .bottom) { toastOverlay }
        .animation(.easeOut(duration: 0.18), value: model.zoomedTileID)
        .animation(.easeOut(duration: 0.18), value: model.connectingOverlay)
        .animation(.easeOut(duration: 0.18), value: model.pendingConfirmation)
        .animation(.easeOut(duration: 0.18), value: model.joinDialog != nil)
        .animation(.easeOut(duration: 0.12), value: model.confirmationFocus)
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .animation(.easeOut(duration: 0.15), value: detailBarTile?.id)
        .onChange(of: detailBarTile?.id) { Self.debugDetailBarID = $0 }
        .onAppear { Self.debugDetailBarID = detailBarTile?.id }
        .onChange(of: model.inputFocused) { focused in
            inputFocused = focused
        }
        .onAppear { inputFocused = model.inputFocused }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(Palette.accent.opacity(0.18)).frame(width: 22, height: 22)
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Palette.accent)
            }
            ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { index, crumb in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(Palette.textDim.opacity(0.6))
                }
                if index == model.breadcrumb.count - 1 {
                    Text(crumb)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Palette.text)
                        .lineLimit(1)
                } else {
                    BreadcrumbButton(title: crumb) { model.popTo(depth: index) }
                }
            }
            Spacer()
            Circle()
                .fill(model.snapshot.online ? Palette.ok : Palette.warn)
                .frame(width: 7, height: 7)
            Text(model.snapshot.online ? "service online" : "service offline")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(Palette.textDim)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private var inputField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(Palette.accent)
            TextField("Search networks and actions...", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .light))
                .foregroundColor(Palette.text)
                .focused($inputFocused)
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Palette.textDim)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let sections = model.visibleSections
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    VStack(alignment: .leading, spacing: 8) {
                        if section.role == .status && index > 0 {
                            Divider().overlay(Palette.border.opacity(0.6))
                                .padding(.bottom, 2)
                        }
                        sectionLabel(section.label)
                        tileGrid(section.tiles, offset: sectionOffset(sections, at: index))
                    }
                }
                if case .root = model.currentScreen, model.actionTiles.isEmpty, !model.query.isEmpty {
                    Text("No matching actions")
                        .font(.system(size: 12))
                        .foregroundColor(Palette.textDim)
                        .padding(.horizontal, 4)
                }
            }
            .padding(14)
        }
        .scrollContentBackground(.hidden)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .tracking(1.2)
            .foregroundColor(Palette.textDim.opacity(0.8))
            .padding(.horizontal, 4)
    }

    private func sectionOffset(_ sections: [TileSection], at index: Int) -> Int {
        sections.prefix(index).reduce(0) { $0 + $1.tiles.count }
    }

    private func tileGrid(_ tiles: [Tile], offset: Int) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 212), spacing: 8)], spacing: 8) {
            ForEach(Array(tiles.enumerated()), id: \.element.id) { index, tile in
                TileView(tile: tile, selected: offset + index == model.selectedIndex)
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: TileFramesKey.self,
                                value: [tile.id: geo.frame(in: .named("panel"))])
                        }
                    )
                    .onTapGesture {
                        guard !tile.disabled else { return }
                        model.selectedIndex = offset + index
                        model.execute(tile)
                    }
            }
        }
    }

    @ViewBuilder private var zoomOverlay: some View {
        if let id = model.zoomedTileID,
           let tile = model.visibleTiles.first(where: { $0.id == id }),
           let anchor = tileFrames[id] {
            let zoomWidth = min(640, max(anchor.width * 2, 420))
            let extraLines = CGFloat(max(0, tile.subtitle.split(separator: "\n").count - 1))
            let estimatedHeight: CGFloat = 130 + extraLines * 26
            let centerX = min(max(anchor.midX, zoomWidth / 2 + 14), 720 - zoomWidth / 2 - 14)
            let centerY = min(max(anchor.midY, estimatedHeight / 2 + 14),
                              520 - estimatedHeight / 2 - 14)
            ZStack {
                Palette.scrim
                    .contentShape(Rectangle())
                    .onTapGesture { model.unzoom() }
                TileView(tile: tile, selected: true, zoomed: true)
                    .frame(width: zoomWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .position(x: centerX, y: centerY)
                    .onTapGesture { model.execute(tile) }
                    .transition(
                        .scale(scale: max(0.45, anchor.width / zoomWidth))
                            .combined(with: .opacity))
            }
        }
    }

    @ViewBuilder private var connectingOverlayView: some View {
        if let tile = model.connectingOverlayTile {
            ZStack {
                Palette.scrim
                    .contentShape(Rectangle())
                    .onTapGesture { model.dismissConnectingOverlay() }
                TileView(tile: tile, selected: true, zoomed: true)
                    .frame(width: 480)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture { model.dismissConnectingOverlay() }
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
    }

    @ViewBuilder private var confirmationOverlayView: some View {
        if let tile = model.confirmationTile, let confirmation = model.pendingConfirmation {
            ZStack {
                Palette.scrim
                    .contentShape(Rectangle())
                    .onTapGesture { model.cancelConfirmation() }
                TileView(
                    tile: tile, selected: true, zoomed: true,
                    confirmation: ConfirmationButtons(
                        label: confirmation.confirmLabel,
                        focus: model.confirmationFocus,
                        confirm: { model.confirmPending() },
                        cancel: { model.cancelConfirmation() }))
                    .frame(width: 480)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture {} // clicks on the dialog body are inert
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
    }

    @ViewBuilder private var joinDialogOverlayView: some View {
        if let dialog = model.joinDialog {
            ZStack {
                Palette.scrim
                    .contentShape(Rectangle())
                    .onTapGesture { model.cancelJoinDialog() }
                JoinDialogView(
                    dialog: dialog,
                    input: Binding(get: { model.joinDialog?.input ?? "" },
                                   set: { model.setJoinInput($0) }),
                    submit: { model.submitJoinDialog() },
                    cancel: { model.cancelJoinDialog() })
                    .frame(width: 480)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture {} // clicks on the dialog body are inert
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
    }

    @ViewBuilder private var toastOverlay: some View {
        if let toast = model.toast {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Palette.ok)
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Palette.text)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Palette.toastSurface))
            .overlay(Capsule().strokeBorder(Palette.ok.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 10, y: 3)
            .padding(.bottom, 42)
            .allowsHitTesting(false)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var zoomedIsCopy: Bool {
        model.visibleTiles.first { $0.id == model.zoomedTileID }?.kind.isCopy ?? false
    }

    /// The selected tile when its text is truncated and no modal presentation is up.
    /// Zoom, confirmation, join dialog and the connecting/service-wait overlay already present
    /// full text, so the bar stays hidden behind them.
    private var detailBarTile: Tile? {
        guard model.zoomedTileID == nil,
              model.pendingConfirmation == nil,
              model.joinDialog == nil,
              !model.connectingOverlay,
              let tile = model.selectedTile,
              tileTruncation[tile.id] == true
        else { return nil }
        return tile
    }

    @ViewBuilder private var detailBar: some View {
        if let tile = detailBarTile {
            VStack(alignment: .leading, spacing: 3) {
                Text(TileText.attributed(tile.title, size: 12.5, weight: .semibold,
                                         monospacedAfterFirstWord: tile.monoTitleSuffix))
                    .foregroundColor(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if !tile.subtitle.isEmpty {
                    ScrollView {
                        Text(TileText.attributed(tile.subtitle, size: 11, weight: .regular))
                            .foregroundColor(Palette.textDim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .background(GeometryReader { geo in
                                Color.clear.preference(key: DetailSubtitleHeightKey.self,
                                                       value: geo.size.height)
                            })
                    }
                    .frame(height: min(max(detailSubtitleHeight, 1), 84))
                    .onPreferenceChange(DetailSubtitleHeightKey.self) { detailSubtitleHeight = $0 }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface)
            .accessibilityIdentifier("myzt.detailBar")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if model.joinDialog != nil {
                hint("↵", "join")
                hint("esc", "cancel")
            } else if model.pendingConfirmation != nil {
                hint("↵", model.confirmationFocus == .confirm ? "confirm" : "cancel")
                hint("←→ ⇥", "choose")
                hint("esc", "cancel")
            } else if model.connectingOverlay {
                hint("esc", "dismiss")
                hint("↵", "dismiss")
                hint("⌫", "dismiss")
            } else if model.zoomedTileID != nil {
                hint("↵", zoomedIsCopy ? "copy" : "view")
                hint("esc", "zoom out")
                hint("⌫", "zoom out")
            } else {
                hint("↑↓", "navigate")
                hint("↵", "run")
                hint("esc", model.stack.count > 1 ? "back" : "close to tray")
                hint("⌫", "up")
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(Palette.text)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Palette.border))
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(Palette.textDim)
        }
    }
}

/// Modal "Join New Network" card: ID field, inline message, Cancel and Join buttons.
/// The field owns its focus; the panel's key monitor lets typing through while it is open.
struct JoinDialogView: View {
    let dialog: JoinDialog
    @Binding var input: String
    let submit: () -> Void
    let cancel: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(Palette.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Join New Network")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Palette.text)
                    Text("Enter the 16-digit network ID")
                        .font(.system(size: 13))
                        .foregroundColor(Palette.textDim)
                }
            }
            TextField("8286ac0e4c123456", text: $input)
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .regular, design: .monospaced))
                .foregroundColor(Palette.text)
                .focused($fieldFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.surface))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(dialog.message != nil ? Palette.warn : Palette.accent.opacity(0.7),
                                      lineWidth: 1.5))
                .onSubmit {} // Enter is handled by the panel's key monitor
            HStack(spacing: 10) {
                Text(dialog.message ?? "\(dialog.input.count)/\(NetworkID.length)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(dialog.message != nil ? Palette.warn : Palette.textDim)
                Spacer()
                Button(action: cancel) {
                    HStack(spacing: 6) {
                        Text("Cancel").font(.system(size: 12, weight: .medium))
                        Text("esc").font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(Palette.textDim)
                    }
                    .foregroundColor(Palette.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.surfaceHover))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.border))
                }
                .buttonStyle(.plain)
                Button(action: submit) {
                    HStack(spacing: 6) {
                        Text("Join").font(.system(size: 12, weight: .semibold))
                        Text("↵").font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Palette.info.opacity(dialog.isValid ? 0.9 : 0.3)))
                }
                .buttonStyle(.plain)
                .disabled(!dialog.isValid)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.zoomSurface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 6)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = true }
        }
    }
}

struct ConfirmationButtons {
    let label: String
    let focus: ConfirmationButton
    let confirm: () -> Void
    let cancel: () -> Void
}

struct TileView: View {
    let tile: Tile
    let selected: Bool
    var zoomed: Bool = false
    var confirmation: ConfirmationButtons?
    @State private var hovering = false
    @State private var titleTruncated = false
    @State private var subtitleTruncated = false

    private var isStatus: Bool { tile.role == .status }

    private var anyTruncated: Bool { titleTruncated || subtitleTruncated }

    private var connectingHelp: String {
        if case .waiting = tile.kind { return "Waiting — the ZeroTier service is not responding yet" }
        return "Connecting — network is not ready yet"
    }

    /// Renders a single-line text and emits its ideal (untruncated) width via a hidden fixed-size
    /// probe of the same attributed string. The available width is measured once on the text column
    /// (see `body`); a line is cut when its ideal width exceeds that stable available width.
    private func measuredLine(_ attributed: AttributedString, line: String, color: Color) -> some View {
        Text(attributed)
            .foregroundColor(color)
            .lineLimit(1)
            .background(
                Text(attributed)
                    .fixedSize()
                    .hidden()
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: TextWidthKey.self,
                                               value: ["\(line).ideal": geo.size.width])
                    })
            )
    }

    @ViewBuilder private var titleView: some View {
        if zoomed {
            Text(TileText.attributed(tile.title, size: 17, weight: .semibold,
                                     monospacedAfterFirstWord: tile.monoTitleSuffix))
                .foregroundColor(Palette.text)
        } else {
            measuredLine(TileText.attributed(tile.title, size: 12.5, weight: .medium,
                                             monospacedAfterFirstWord: tile.monoTitleSuffix),
                         line: "title",
                         color: isStatus || tile.disabled ? Palette.textDim : Palette.text)
        }
    }

    @ViewBuilder private var subtitleView: some View {
        if !tile.subtitle.isEmpty {
            if zoomed && tile.subtitle.contains("\n") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(tile.subtitle.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                        subtitleLine(String(line))
                    }
                }
                .padding(.top, 4)
            } else if zoomed {
                Text(TileText.attributed(tile.subtitle, size: 13, weight: .regular))
                    .foregroundColor(Palette.textDim)
            } else {
                measuredLine(TileText.attributed(tile.subtitle, size: 10.5, weight: .regular),
                             line: "subtitle",
                             color: Palette.textDim.opacity(isStatus ? 0.75 : 1))
            }
        }
    }

    @ViewBuilder private func subtitleLine(_ line: String) -> some View {
        if let link = tile.link, line == link.absoluteString {
            Link(destination: link) {
                Text(line)
                    .font(.system(size: 13))
                    .underline()
                    .foregroundColor(Palette.accent)
            }
            .onHover { inside in
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        } else {
            Text(TileText.attributed(line, size: 13, weight: .regular))
                .foregroundColor(Palette.textDim)
        }
    }

    var body: some View {
        HStack(spacing: zoomed ? 14 : 10) {
            tileIcon
            VStack(alignment: .leading, spacing: zoomed ? 4 : 2) {
                titleView
                subtitleView
                if zoomed, let confirmation {
                    confirmationButtons(confirmation)
                } else if zoomed {
                    zoomHint
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { geo in
                Color.clear.preference(key: TextWidthKey.self, value: ["avail": geo.size.width])
            })
            Spacer(minLength: 4)
            if tile.isToggle {
                toggleIndicator
            } else if tile.pending {
                ProgressView().controlSize(.mini)
            }
            if tile.connecting {
                Image(systemName: "hourglass")
                    .font(.system(size: zoomed ? 16 : 12, weight: .medium))
                    .foregroundColor(Palette.warn.opacity(0.9))
            }
        }
        .padding(.horizontal, zoomed ? 18 : 12)
        .padding(.vertical, zoomed ? 14 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { tileBackground }
        .overlay(tileBorder)
        .shadow(color: zoomed ? .black.opacity(0.55) : .clear, radius: zoomed ? 24 : 0, y: zoomed ? 6 : 0)
        .shadow(color: !isStatus && selected && !zoomed ? Palette.accent.opacity(0.25) : .clear,
                radius: !isStatus && selected && !zoomed ? 6 : 0)
        .opacity(tile.disabled && !isStatus && !tile.connecting ? 0.75 : 1)
        .help(tile.connecting ? connectingHelp : "")
        .preference(key: TileTruncationKey.self, value: zoomed ? [:] : [tile.id: anyTruncated])
        .onPreferenceChange(TextWidthKey.self) { widths in
            let avail = widths["avail"] ?? 0
            titleTruncated = avail > 1 && (widths["title.ideal"] ?? 0) > avail + 0.5
            subtitleTruncated = avail > 1 && (widths["subtitle.ideal"] ?? 0) > avail + 0.5
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: selected)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var tileIcon: some View {
        Image(systemName: tile.symbol)
            .font(.system(size: zoomed ? 20 : 15, weight: .medium))
            .foregroundColor(zoomed ? Palette.color(tile.accent == .neutral ? .accent : tile.accent)
                             : (isStatus ? Palette.textDim.opacity(0.7) : Palette.color(tile.accent)))
            .frame(width: zoomed ? 28 : 22)
    }

    private var zoomHint: some View {
        Text(tile.connecting ? "Click or press esc to dismiss"
             : (tile.kind.isCopy ? "Click again or press ↵ to copy"
                : (tile.link != nil ? "Click the link to open it" : "Read-only value")))
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(tile.connecting ? Palette.warn.opacity(0.9)
                             : (tile.kind.isCopy ? Palette.accent.opacity(0.9)
                                : Palette.textDim.opacity(0.7)))
    }

    @ViewBuilder private var tileBackground: some View {
        if tile.connecting {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let phase = (sin(context.date.timeIntervalSinceReferenceDate * .pi / 1.5) + 1) / 2
                RoundedRectangle(cornerRadius: zoomed ? 14 : 10, style: .continuous)
                    .fill(zoomed ? Palette.zoomSurface : Palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: zoomed ? 14 : 10, style: .continuous)
                            .fill(LinearGradient(
                                colors: [Palette.connectingColor(phase).opacity(0.22),
                                         Palette.connectingColor(1 - phase).opacity(0.06)],
                                startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .overlay(
                        RoundedRectangle(cornerRadius: zoomed ? 14 : 10, style: .continuous)
                            .strokeBorder(Palette.connectingColor(phase).opacity(selected ? 0.95 : 0.5),
                                          lineWidth: zoomed ? 1.25 : (selected ? 1.5 : 1)))
            }
        } else {
            RoundedRectangle(cornerRadius: zoomed ? 14 : 10, style: .continuous)
                .fill(zoomed ? Palette.zoomSurface
                      : (isStatus ? (hovering ? Color.white.opacity(0.04) : Color.white.opacity(0.015))
                         : (selected || hovering ? Palette.surfaceHover : Palette.surface)))
        }
    }

    private var tileBorder: some View {
        RoundedRectangle(cornerRadius: zoomed ? 14 : 10, style: .continuous)
            .strokeBorder(
                tile.connecting ? Color.clear
                : (zoomed ? (confirmation != nil ? Palette.danger.opacity(0.65)
                             : (tile.kind.isCopy ? Palette.accent.opacity(0.65) : Palette.border))
                   : (isStatus ? (selected ? Palette.accent.opacity(0.6) : Palette.border.opacity(0.45))
                      : (selected ? Palette.accent.opacity(0.85) : Palette.border))),
                style: StrokeStyle(
                    lineWidth: zoomed ? 1.25 : (isStatus ? (selected ? 1 : 0.5) : (selected ? 1.5 : 1)),
                    dash: tile.kind.isSavedNetwork ? [4, 3] : []))
    }

    private func confirmationButtons(_ confirmation: ConfirmationButtons) -> some View {
        let cancelFocused = confirmation.focus == .cancel
        let confirmFocused = confirmation.focus == .confirm
        return HStack(spacing: 10) {
            Button(action: confirmation.cancel) {
                HStack(spacing: 6) {
                    Text("Cancel").font(.system(size: 12, weight: .medium))
                    Text(cancelFocused ? "↵" : "esc")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(Palette.textDim)
                }
                .foregroundColor(Palette.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.surfaceHover))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(cancelFocused ? Palette.accent : Palette.border,
                                      lineWidth: cancelFocused ? 2 : 1))
            }
            .buttonStyle(.plain)
            Button(action: confirmation.confirm) {
                HStack(spacing: 6) {
                    Text(confirmation.label).font(.system(size: 12, weight: .semibold))
                    if confirmFocused {
                        Text("↵").font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.danger.opacity(0.85)))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white, lineWidth: confirmFocused ? 2 : 0))
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 6)
    }

    private var toggleIndicator: some View {
        Capsule()
            .fill(tile.toggleOn ? Palette.ok.opacity(0.9) : Palette.textDim.opacity(0.35))
            .frame(width: 26, height: 15)
            .overlay(
                Circle()
                    .fill(Color.white)
                    .frame(width: 11, height: 11)
                    .offset(x: tile.toggleOn ? 5.5 : -5.5)
                    .animation(.easeOut(duration: 0.15), value: tile.toggleOn))
            .overlay(
                Capsule().strokeBorder(
                    tile.pending ? Palette.accent : Color.clear, lineWidth: 1))
    }
}

/// An ancestor crumb in the header; clicking returns to that view.
private struct BreadcrumbButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(hovering ? Palette.text : Palette.textDim)
                .underline(hovering)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Go to \(title)")
        .onHover { hovering = $0 }
    }
}
