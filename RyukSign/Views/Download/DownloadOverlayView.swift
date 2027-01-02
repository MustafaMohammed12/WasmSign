//
//  DownloadOverlayView.swift
//  RyukSign
//
//  Created by Ryuk on 13.10.2025.
//

import SwiftUI
import NimbleViews

/// What the floating download button opens: one chic
/// clear-glass card floating over the app (no opaque grey
/// sheet), header actions and row buttons inverted
/// white/black glass like everywhere else.
struct DownloadMenu: View {
	@Binding var isPresented: Bool
	/// Navigating while the card is still up gets lost
	@Binding var afterClose: (() -> Void)?

	@ObservedObject private var _manager = DownloadManager.shared
	@StateObject private var _model = DownloadsSummaryModel()
	@AppStorage("Feather.dynamicOverlaySize") private var _fitsContent = true
	@Environment(\.glassClarity) private var _clarity
	@Environment(\.verticalSizeClass) private var _verticalSizeClass
	private var _isLandscape: Bool { _verticalSizeClass == .compact }

	@State private var _headerHeight: CGFloat = 78
	@ScaledMetric private var _rowHeight: CGFloat = 68
	@ScaledMetric private var _sectionHeight: CGFloat = 36

	/// Extra clearance under the card, past what the
	/// presenter already adds (safe area + 12). 52 lifts
	/// the card a little above the floating tab bar so
	/// the two glass surfaces never touch or overlap —
	/// a small breathing gap, not a float. Reported in
	/// `cardHeight` below.
	private var _tabBarClearance: CGFloat {
		// The landscape bar is shorter and height is scarce,
		// so it gets a smaller lift: 24 vs portrait's 52.
		guard UIDevice.current.userInterfaceIdiom == .phone else { return 0 }
		return _isLandscape ? 24 : 52
	}

	/// Mostly-opaque backing under Apple's clear glass
	/// (owner order 2027-01-02: real Apple clear glass,
	/// not too transparent, every word fully clear).
	/// Same recipe as the update card and the backup
	/// capsule — regularMaterial blur plus this
	/// system-background fill — so the clear glass reads
	/// as glass at the rim while the page behind never
	/// competes with the card's text. The clarity
	/// slider still moves it a little (frostier towards
	/// Frosted), but the floor is 0.92 even at Clear:
	/// this is a modal card, so the page behind stays
	/// a faint colour wash, never readable text, in
	/// light or dark.
	private var _backingOpacity: Double {
		min(0.97, 0.92 + GlassTransparency.surfaceFrost(_clarity) * 0.12)
	}

	private var _summary: DownloadProgressSummary { _model.summary }
	private var _isPaused: Bool { _summary.phase == .paused }
	private var _isIdle: Bool { _manager.downloads.isEmpty && _manager.failedDownloads.isEmpty }

	private var _height: CGFloat {
		let screen = UIScreen.main.bounds.height
		// Landscape: 0.68 of ~390pt starves the list; the
		// presenter already clamps to the safe area, so
		// allow 0.84 there. Portrait keeps 0.68.
		let cap = _isLandscape ? max(220, screen - _tabBarClearance - 58) : screen * 0.68
		guard _fitsContent else { return cap }
		let recent = _manager.recent.isEmpty ? 0 : _sectionHeight + _rowHeight * CGFloat(_manager.recent.count)
		let fitted = _headerHeight + _rowHeight * CGFloat(_manager.downloads.count) + recent
		// Never shorter than header + one row, never taller
		// than the screen leaves above the safe area; the
		// list scrolls for anything beyond that.
		// Capped well under the screen so card + top pad +
		// tab-bar clearance always fit the presented frame;
		// a taller report was clipped by the frame and the
		// fixed-height card overflowed over the tab bar.
		return min(max(fitted, _headerHeight + _rowHeight), cap)
	}

	private var _status: String {
		guard !_manager.downloads.isEmpty else { return .localized("%lld failed", arguments: _manager.failedDownloads.count) }
		guard _summary.phase == .downloading, _model.speed > 0 else { return _summary.detail }
		let left = Double(_model.bytesExpected - _model.bytesDownloaded) / Double(_model.speed)
		return "\(_model.speed.formattedByteCount)/s" + (left > 0 ? " · \(DownloadTime.left(left))" : "")
	}

	var body: some View {
		VStack(spacing: 0) {
			_header.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _headerHeight = $0 }
			_list
		}
		.frame(height: _height)
		.background {
			ZStack {
				RoundedRectangle(cornerRadius: 32, style: .continuous)
					.fill(.regularMaterial)
				RoundedRectangle(cornerRadius: 32, style: .continuous)
					.fill(Color(.systemBackground).opacity(_backingOpacity))
			}
		}
		.clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
		// Apple's own clear Liquid Glass for the card
		// shell, over the mostly-opaque backing above:
		// the rim/refraction reads as real clear glass,
		// never so transparent that the page behind
		// washes out the text. One glass pass for the
		// whole card, non-interactive (it contains
		// buttons and a scrolling list), so scrolling
		// stays free. Before iOS 26 the material
		// backing alone is the surface.
		.modifier(_AppleClearGlassCard())
		.overlay(
			RoundedRectangle(cornerRadius: 32, style: .continuous)
				.strokeBorder(Color.primary.opacity(0.20), lineWidth: 0.8)
		)
		.overlay(alignment: .top) {
			Capsule().fill(Color.primary.opacity(0.38)).frame(width: 44, height: 5).padding(.top, 8)
		}
		.shadow(color: .black.opacity(0.28), radius: 26, y: 12)
		.padding(.horizontal, 12)
		.padding(.top, 10)
		.padding(.bottom, _tabBarClearance)
		// Exactly the reported height, anchored to the top
		// of the presented frame. The old maxHeight +
		// ignoresSafeArea let the card overflow below the
		// frame (and the screen) when the frame was stale.
		.frame(maxWidth: .infinity, alignment: .top)
		.modifier(DownloadSheetClearBackground())
		.cardHeight(_height + 10 + _tabBarClearance)
		.task(id: _manager.downloads.map(\.id)) { _model.bind(to: _manager.downloads) }
		.onChange(of: _isIdle) { if $0 { isPresented = false } }
	}

	private var _header: some View {
		VStack(spacing: 14) {
			HStack(spacing: 8) {
				Button(action: _openPage) {
					VStack(alignment: .leading, spacing: 6) {
						HStack(spacing: 5) {
							Text(verbatim: .localized("Downloads")).font(.wasm(.title2).bold())
							Image(systemName: "chevron.forward").font(.wasm(.footnote).bold()).foregroundStyle(Color.primary.opacity(0.65))
						}
						// Mockup status pill: solid teal capsule,
						// white semibold text — readable at a
						// glance over any page, light or dark.
						HStack(spacing: 6) {
							Circle().fill(Color.white).frame(width: 7, height: 7)
							Text(_status)
								.font(.wasm(.subheadline).weight(.semibold))
								.foregroundStyle(Color.white)
								.monospacedDigit()
						}
						.padding(.horizontal, 11)
						.padding(.vertical, 5)
						.background(Color.teal.opacity(0.88), in: Capsule())
						.overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8))
					}
					.lineLimit(1)
					.minimumScaleFactor(0.8)
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.layoutPriority(1)
				.accessibilityHint(String.localized("Show All"))

				Spacer(minLength: 0)

				// One download already has pause/resume on its
				// row; a second pause-all here only crowded the
				// title into the buttons. Keep it for many.
				if _manager.downloads.count > 1, _summary.downloadingCount + _summary.pausedCount > 0 {
					RoundButton(title: _isPaused ? String.localized("Resume All") : String.localized("Pause All"), systemImage: _isPaused ? "play.fill" : "pause.fill") {
						_isPaused ? _manager.resumeAllDownloads() : _manager.pauseAllDownloads()
					}
				}
				Menu { _menu } label: {
					RoundButton.Face(title: .localized("Options"), systemImage: "ellipsis", tint: .wasmAction)
				}
				RoundButton(title: .localized("Close"), systemImage: "xmark", tint: .wasmAction) { isPresented = false }
			}

			// Mockup progress bar under the header, for
			// one download too, not only many.
			if !_manager.downloads.isEmpty {
				DownloadPhaseBar(phase: _summary.phase, progress: _summary.progress, height: 6)
			}
		}
		.padding(.horizontal, 16)
		.padding(.top, 20)
		.padding(.bottom, 6)
	}

	@ViewBuilder
	private var _menu: some View {
		Button(String.localized("Show All"), systemImage: "list.bullet", action: _openPage)
		if !_manager.recent.isEmpty {
			Button(String.localized("Clear Recent"), systemImage: "checkmark.circle") { _manager.clearRecent() }
		}
		if _manager.downloads.contains(where: \.canCancel) {
			Button(String.localized("Cancel All"), systemImage: "xmark.circle", role: .destructive) {
				Confirmation.cancelDownloads.ask(String.localized("Cancel All"), button: .localized("Proceed")) {
					_manager.downloads.filter(\.canCancel).forEach(_manager.cancelDownload)
				}
			}
		}
	}

	private var _list: some View {
		let library = Storage.shared.libraryUUIDs
		return List {
			ForEach(_manager.downloads) { download in
				ActiveDownloadRow(download: download, showsCancel: true, leave: _leave)
					.modifier(MenuRow(height: _rowHeight))
			}

			if !_manager.recent.isEmpty {
				Text(verbatim: .localized("Recent"))
					.font(.wasm(.subheadline).weight(.semibold))
					.foregroundStyle(Color.primary)
					.frame(maxWidth: .infinity, alignment: .leading)
					.modifier(MenuRow(height: _sectionHeight))
				ForEach(_manager.recent) { record in
					DownloadHistoryRow(record: record, isInLibrary: library.contains(record.libraryUUID ?? ""), leave: _leave) { _manager.dismissRecent([record]) }
						.modifier(MenuRow(height: _rowHeight))
				}
			}
		}
		.listStyle(.plain)
		.scrollContentBackground(.hidden)
		.safeAreaInset(edge: .bottom) { Color.clear.frame(height: 10) }
		.environment(\.defaultMinListRowHeight, 0)
	}

	private func _openPage() { _leave(DownloadsNavigator.shared.open) }

	private func _leave(_ action: @escaping () -> Void) {
		afterClose = action
		isPresented = false
	}
}

private struct MenuRow: ViewModifier {
	let height: CGFloat

	func body(content: Content) -> some View {
		content
			.frame(minHeight: height)
			.listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
			.listRowBackground(Color.clear)
			.listRowSeparator(.visible, edges: .bottom)
			.listRowSeparatorTint(Color.primary.opacity(0.08))
	}
}

/// Real Apple clear Liquid Glass (`.clear`, not
/// interactive) for the downloads card shell on iOS 26.
/// The mostly-opaque material backing in `DownloadMenu`
/// sits under it, so the card is clear glass without
/// being too transparent and its text stays fully
/// clear over any page.
private struct _AppleClearGlassCard: ViewModifier {
	func body(content: Content) -> some View {
		#if compiler(>=6.2)
		if #available(iOS 26.0, *) {
			content.glassEffect(.clear,
			                    in: .rect(cornerRadius: 32))
		} else { content }
		#else
		content
		#endif
	}
}

/// The downloads card is its own floating glass surface, so
/// the sheet behind it must be transparent — no grey sheet
/// box around the glass (iOS 16.4+; older keeps the sheet).
private struct DownloadSheetClearBackground: ViewModifier {
	@ViewBuilder
	func body(content: Content) -> some View {
		if #available(iOS 16.4, *) {
			content
				.presentationBackground(.clear)
				.presentationDragIndicator(.hidden)
		} else {
			content.presentationDragIndicator(.hidden)
		}
	}
}
