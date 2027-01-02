//
//  SelfUpdateSheet.swift
//  RyukSign
//
//  Created by Ryuk on 05.07.2026.
//

import SwiftUI
import UIKit.UISelectionFeedbackGenerator
import NimbleViews

// MARK: - Watusi-style What's New, glass and floating
//
// Mustafa's order 2026-12-30: exactly like Watusi's What's New
// (paged: What's New / More Features / Fixes & Improvements,
// outline icon + title + detail rows, Try It pills, Continue,
// Previous Versions) but glass and floating — and this is BOTH
// the update-available card and the post-update card. It must
// be completely soft and smooth, zero stutter:
//  - presentation/dismissal: one spring, transform + opacity
//    only (no layout animation, no animated shadows);
//  - paging: native paging scroll (TabView on iOS 16),
//    finger-following; the dots morph live with the
//    fractional scroll position (isolated model, so only
//    the dots re-render per scroll tick), and delight
//    lives around it — direction-aware header slide/fade,
//    staggered row reveal, selection haptic;
//  - glass: ONE wasmGlassSurface for the whole card over a
//    readability floor (page-coloured fill, slider-driven
//    with a minimum, like the Downloads card) plus a dimmed
//    backdrop — the shared surface frost alone is ~13% at
//    the default clarity, so over a saturated hero the app
//    behind read straight through and collided with the
//    card's own text (v6.11 screenshot). No live backdrop
//    blur; rows and every button in the card are flat fills,
//    never a material/glassEffect per element — live
//    interactive glass on Update/Previous/Hide was a
//    backdrop pass per button on every paging/drag frame;
//  - pages are parsed once when the card is built, no fetch
//    or heavy work on present;
//  - Try It / Previous Versions navigate only after the
//    dismissal animation finishes;
//  - Reduce Motion: plain crossfade.
// The old card's heaviness (blurred sheen ellipse, stacked
// shadows, colourful shadowed tiles, double spring) is gone.

private let _watusiGreen = Color(red: 0.075, green: 0.66, blue: 0.42)
private let _watusiPill = Color(red: 0.145, green: 0.827, blue: 0.4)

/// Where a feature's Try It pill takes him.
private enum _TryDestination {
	case tab(TabEnum)
	case settings(SettingsRoute)

	@MainActor
	func open() {
		switch self {
		case .tab(let tab): TabSelectionObserver.shared.open(tab)
		case .settings(let route): AppNavigationManager.shared.openSettings(route)
		}
	}
}

/// One What's New row, Watusi style.
private struct _Feature: Identifiable {
	let id: Int
	let title: String
	let detail: String
	let isFix: Bool
	let isMore: Bool

	var icon: String {
		let text = (title + " " + detail).lowercased()
		switch true {
		case text.contains("tweak") || text.contains("تويك"): return "wrench.and.screwdriver"
		case text.contains("telegram") || text.contains("تيليجرام"): return "paperplane"
		case text.contains("librar") || text.contains("مكتبة"): return "books.vertical"
		case text.contains("categor") || text.contains("تصنيف"): return "square.grid.2x2"
		case text.contains("game") || text.contains("ألعاب"): return "gamecontroller"
		case text.contains("notif") || text.contains("إشعار"): return "bell.badge"
		case text.contains("tab bar") || text.contains("تاب بار"): return "rectangle.split.3x1"
		case text.contains("glass") || text.contains("transparen") || text.contains("زجاج") || text.contains("شفافية"): return "circle.hexagongrid"
		case text.contains("hero") || text.contains("home") || text.contains("هيرو"): return "house"
		case text.contains("source") || text.contains("repo") || text.contains("trybox") || text.contains("مصدر") || text.contains("سورس"): return "square.stack.3d.up"
		case text.contains("certif") || text.contains("revoke") || text.contains("شهادة"): return "checkmark.seal"
		case text.contains("sign") || text.contains("توقيع"): return "signature"
		case text.contains("search") || text.contains("بحث"): return "magnifyingglass"
		case text.contains("download") || text.contains("تحميل") || text.contains("تنزيل"): return "arrow.down.circle"
		case text.contains("icon") || text.contains("أيقونة"): return "app.badge"
		case text.contains("background") || text.contains("banner") || text.contains("خلفية"): return "photo"
		case text.contains("speed") || text.contains("fast") || text.contains("smooth") || text.contains("سرعة") || text.contains("ناعم"): return "bolt"
		case text.contains("update") || text.contains("تحديث"): return "arrow.triangle.2.circlepath"
		case text.contains("fix") || text.contains("crash") || text.contains("إصلاح"): return "hammer"
		default: return "sparkles"
		}
	}

	var destination: _TryDestination? {
		let text = (title + " " + detail).lowercased()
		switch true {
		case text.contains("tweak") || text.contains("تويك"):
			return .tab(.tweaks)
		case text.contains("telegram") || text.contains("source") || text.contains("repo")
			|| text.contains("trybox") || text.contains("مصدر") || text.contains("سورس"):
			return .tab(.sources)
		case text.contains("librar") || text.contains("مكتبة"):
			return .tab(.library)
		case text.contains("search") || text.contains("بحث"):
			return .tab(.search)
		case text.contains("tab bar") || text.contains("تاب بار"):
			return .settings(SettingsRoute(page: .tabBar))
		case text.contains("glass") || text.contains("transparen") || text.contains("appearance")
			|| text.contains("font") || text.contains("زجاج") || text.contains("شفافية"):
			return .settings(SettingsRoute(page: .appearance))
		case text.contains("app icon") || text.contains("أيقونة التطبيق"):
			return .settings(SettingsRoute(page: .appIcon))
		case text.contains("notif") || text.contains("keep") || text.contains("إشعار"):
			return .settings(SettingsRoute(page: .notifications))
		case text.contains("certif") || text.contains("revoke") || text.contains("شهادة"):
			return .settings(SettingsRoute(page: .certificates))
		case text.contains("sign") || text.contains("file picker") || text.contains("توقيع"):
			return .settings(SettingsRoute(page: .signingOptions))
		case text.contains("download") || text.contains("تحميل") || text.contains("تنزيل"):
			return .tab(.downloads)
		case text.contains("update") || text.contains("تحديث"):
			return .settings(SettingsRoute(page: .selfUpdates))
		case text.contains("home") || text.contains("hero") || text.contains("banner")
			|| text.contains("background") || text.contains("landscape")
			|| text.contains("هيرو") || text.contains("خلفية") || text.contains("لاند"):
			return .tab(.home)
		default:
			// No meaningful place to try it — hide Try It
			// instead of dumping him on Home.
			return nil
		}
	}
}

private enum _PageKind: Int, Identifiable {
	case whatsNew, more, fixes
	var id: Int { rawValue }

	var title: String {
		switch self {
		case .whatsNew: "What's New"
		case .more: "More Features"
		case .fixes: "Fixes & Improvements"
		}
	}

	var subtitle: String {
		switch self {
		case .whatsNew: ""
		case .more: "Other additions in this update."
		case .fixes: "Other notable changes in this update."
		}
	}

	var icon: String {
		switch self {
		case .whatsNew: "sparkles"
		case .more: "wand.and.stars"
		case .fixes: "wrench.and.screwdriver"
		}
	}
}

private struct _Page: Identifiable {
	let kind: _PageKind
	let features: [_Feature]
	var id: Int { kind.id }
}

/// Release notes ("- **Title** — detail" bullets, English then
/// Arabic) become paged rows. Headings steer the page when the
/// notes carry them; otherwise fix-words land on Fixes, the
/// first five features headline What's New and the rest go to
/// More Features — Watusi's exact split. Parsed once.
private enum _NotesParser {
	/// One-entry memo: the pager struct is rebuilt on every
	/// card-drag frame (Equatable skips its body, not its
	/// init), so without this the notes re-parsed per frame
	/// while swiping the card down. Same notes, same pages.
	private static var _memo: (notes: String, pages: [_Page])?

	static func pages(from notes: String) -> [_Page] {
		if let memo = _memo, memo.notes == notes { return memo.pages }
		let pages = _parse(notes)
		_memo = (notes, pages)
		return pages
	}

	private static func _parse(_ notes: String) -> [_Page] {
		let notes = _detailedNotes(notes)
		var seen = Set<String>()
		let features = _features(from: notes).filter {
			seen.insert($0.title.lowercased()).inserted
		}
		guard !features.isEmpty else { return [] }
		var headline = features.filter { !$0.isFix && !$0.isMore }
		var more = features.filter { $0.isMore && !$0.isFix }
		let fixes = features.filter(\.isFix)
		if headline.count > 5 {
			more = Array(headline.dropFirst(5)) + more
			headline = Array(headline.prefix(5))
		}
		var pages: [_Page] = []
		if !headline.isEmpty { pages.append(_Page(kind: .whatsNew, features: headline)) }
		if !more.isEmpty { pages.append(_Page(kind: .more, features: more)) }
		if !fixes.isEmpty { pages.append(_Page(kind: .fixes, features: fixes)) }
		return pages
	}


	/// Release bodies can arrive as a one-line generic summary
	/// (or empty) even when the build contains a full batch.
	/// The card must never present that as the whole update:
	/// short/generic English notes get the detailed English
	/// notes for the current Wasmio batch, while a real
	/// detailed release body is always used verbatim.
	private static func _detailedNotes(_ notes: String) -> String {
		let english = notes.components(separatedBy: .newlines).filter {
			!$0.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
		}.joined(separator: "\n")
		let meaningful = english.components(separatedBy: .newlines).filter {
			$0.unicodeScalars.contains { CharacterSet.letters.contains($0) }
		}
		let generic = english.lowercased().contains("includes fixes and improvements")
		guard (generic && meaningful.count < 4) || meaningful.count < 4 || english.count < 420 else {
			return notes
		}
		return """
		# What's New
		- **Wasmio identity** — WasmSign is now Wasmio across the home screen, update and post-update cards, notifications, widgets, share extension, Web Manager, backup files and the Google Drive backups folder.
		- **Your data stays put** — Certificates, Library apps, sources, settings, tweaks and backups are preserved. The bundle ID is unchanged, so Wasmio installs over the current copy as a normal update.
		- **Floating glass update card** — The update card now floats in the centre of the screen with Apple Liquid Glass, clear readable text, elastic finger dragging, Update, Later and Install options. There is no separate Download button.
		- **Clear post-update card** — After updating, What's New shows the detailed English changes with a strong green glass Continue button and Later. Install options are not shown after the update is already installed.
		- **Faster Home cache** — Home icons, Top 10 posters, sources and artwork stay cached and paint sooner after relaunch, with less reloading, glitching and scroll stutter.
		# More Features
		- **Stable Top 10 posters** — Poster artwork settles once and stays stable instead of repeatedly changing while you scroll or reopen Home.
		- **No overlapping pills** — Updating, installing and download status pills stack cleanly above the tab bar instead of covering each other.
		- **Draggable backup card** — Backup progress can be moved anywhere with your finger, stays readable over the page, and keeps running in the background with Hide and Cancel.
		- **App Store-style Information** — App details now present seller, size, category, compatibility, languages and age rating in a familiar expandable layout, while Ratings & Reviews remain available.
		# Fixes & Improvements
		- **Single update download** — Self-update no longer downloads the same update twice when a server ignores ranged requests or a chunk needs a retry.
		- **Restore asks for the password first** — Encrypted Google Drive restores verify the password before downloading the full backup, so a wrong password does not waste time or data.
		- **Google sign-in stays on this device** — Drive tokens remain protected in the device Keychain, are not included in plain backups, and are only removed on sign-out or revocation.
		- **Smoother imports and restores** — Large IPA imports, restore copies and metadata loading no longer freeze the interface, and Cancel now stops work promptly.
		- **Readable, scrollable What's New** — Long English release notes wrap fully and scroll inside the card, so feature titles, details and buttons are never clipped.
		"""
	}

	private static func _features(from notes: String) -> [_Feature] {
		// Update / post-update card is English only (owner order).
		var english: [_Feature] = []
		var arabic: [_Feature] = []
		var sectionFix = false
		var sectionMore = false
		var lastWasBullet = false

		for rawLine in notes.components(separatedBy: .newlines) {
			let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
			if trimmed.isEmpty { continue }
			let lower = trimmed.lowercased()
			if trimmed.hasPrefix("#") {
				// English only card: an Arabic heading must
				// not steer English rows that follow it
				// (notes ordered Arabic-first leaked its
				// Fixes/More flags into the English half).
				sectionFix = lower.contains("fix")
				sectionMore = lower.contains("more") || lower.contains("other")
				continue
			}
			if lower.hasPrefix("what's new") || lower.hasPrefix("download") { continue }
			let isBullet = trimmed.hasPrefix("- ") || trimmed.hasPrefix("• ") || trimmed.hasPrefix("* ")
			if lastWasBullet, !isBullet, rawLine.first?.isWhitespace == true,
			   !english.isEmpty {
				let last = english.removeLast()
				english.append(_Feature(
					id: last.id, title: last.title,
					detail: last.detail + " " + trimmed,
					isFix: last.isFix, isMore: last.isMore))
				continue
			}
			lastWasBullet = isBullet
			// Build/release plumbing is not a user feature:
			// CI pipeline, branch, checksum and unsigned-IPA
			// signing notes must never become feature rows.
			let internalMarkers = [
				"circleci", "pipeline ", "(pipeline", "github actions",
				"stable release, built", "built by", "from `main`",
				"unsigned ipa", "sign it with your own certificate",
				"sha256", "asset:", "merge commit", "staging branch"
			]
			if internalMarkers.contains(where: { lower.contains($0) }) { continue }
			var line = trimmed
			for prefix in ["- ", "• ", "* "] where line.hasPrefix(prefix) {
				line = String(line.dropFirst(prefix.count))
			}
			line = line.replacingOccurrences(of: "**", with: "")
				.trimmingCharacters(in: .whitespaces)
			// Markdown separators (---, ***, ___, table rules)
			// and punctuation-only lines are not features —
			// a bare "---" shipped as a More Features row.
			let meaningful = line.unicodeScalars.contains {
				CharacterSet.alphanumerics.contains($0)
			}
			if line.isEmpty || !meaningful { continue }
			if line.allSatisfy({ "-*_=#| ".contains($0) }) { continue }
			let parts = line.components(separatedBy: " — ")
			var title = parts[0].trimmingCharacters(in: .whitespaces)
			var detail = parts.dropFirst().joined(separator: " — ")
				.trimmingCharacters(in: .whitespaces)
			func hasArabic(_ text: String) -> Bool {
				text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
			}
			// A mixed line with an English title is an
			// English row whose detail strayed Arabic:
			// keep the row, drop only the Arabic detail
			// (the whole row used to vanish). A row is
			// Arabic only when its title is.
			let isArabic = hasArabic(title)
			if !isArabic, hasArabic(detail) { detail = "" }
			if detail.isEmpty, let colon = title.firstIndex(of: ":") {
				detail = String(title[title.index(after: colon)...])
					.trimmingCharacters(in: .whitespaces)
				title = String(title[..<colon])
					.trimmingCharacters(in: .whitespaces)
			}
			// Every row needs a real title; placeholder or
			// punctuation titles never reach a page, so an
			// otherwise-empty More Features page stays hidden.
			guard title.count >= 3,
			      title.unicodeScalars.contains(where: {
				      CharacterSet.letters.contains($0)
			      }) else { continue }
			if detail.isEmpty {
				detail = "Included in this update."
			}
			let text = line.lowercased()
			let fixWords = ["fix", "fixed", "crash", "bug", "broken", "resolve", "repair",
			                "corrected", "no longer", "إصلاح", "اتصلح", "مشكلة"]
			let isFix = sectionFix || fixWords.contains { text.contains($0) }
			let feature = _Feature(
				id: (isArabic ? arabic : english).count,
				title: title, detail: detail,
				isFix: isFix, isMore: sectionMore && !isFix)
			if isArabic { arabic.append(feature) } else { english.append(feature) }
			if english.count + arabic.count >= 60 { break }
		}
		let chosen = english
		return Array(chosen.prefix(30))
	}
}

// MARK: - Floating glass presentation

/// Apple's own Liquid Glass for the card shell (owner order
/// 2027-01-02, update AND post-update cards): real
/// `.glassEffect(.regular)` on iOS 26 over a mostly-opaque
/// backing — regularMaterial plus a 90% system-background
/// fill, the same recipe as the backup capsule — so the
/// glass reads as glass at the edges but never so
/// transparent that the page behind competes with the
/// card's text. Before iOS 26 the backing alone is the
/// surface. One glass pass for the whole card, never per
/// row/button, so paging and dragging stay free.
private struct _AppleGlassCard: ViewModifier {
	func body(content: Content) -> some View {
		#if compiler(>=6.2)
		if #available(iOS 26.0, *) {
			content.glassEffect(.regular,
			                    in: .rect(cornerRadius: 36))
		} else { content }
		#else
		content
		#endif
	}
}

/// The card floats in the centre of the screen over the
/// app: tap outside to dismiss, or drag it by its top
/// (grabber/header) — it follows the finger with elastic
/// rubber-band resistance past its on-screen bounds and
/// springs back/settle on release; a long downward drag
/// or flick dismisses. Presentation and dismissal are a
/// single spring on transform + opacity; Reduce Motion
/// crossfades. Nothing here animates layout.
private struct _FloatingGlassCard<Content: View>: View {
	/// Height fits the content by default (owner order
	/// 2027-01-02: no useless empty space) — the maxHeight
	/// cap below still bounds it, and the pager's flexible
	/// list area is what shrinks/scrolls when content is
	/// taller than the cap. fixedHeight only remains for a
	/// caller that truly needs the full-height seat.
	var fixedHeight: Bool = false
	let onDismiss: () -> Void
	@ViewBuilder let content: (_ dismiss: @escaping (@escaping () -> Void) -> Void) -> Content

	@State private var _appeared = false
	@State private var _leaving = false
	/// Free-drag offset from the centred seat. The card is
	/// nearly screen-sized, so on-screen travel is small;
	/// past the bounds the finger still moves it at reduced
	/// rate (rubber band) and release springs it back to
	/// the clamped seat — elastic, never stuck off-screen
	/// and never covering its own buttons.
	@State private var _dragOffset: CGSize = .zero
	@State private var _dragStart: CGSize? = nil
	@State private var _cardSize: CGSize = .zero
	@State private var _containerHeight: CGFloat = 800
	@Environment(\.accessibilityReduceMotion) private var _reduceMotion

	private var _shape: RoundedRectangle {
		RoundedRectangle(cornerRadius: 36, style: .continuous)
	}

	var body: some View {
		GeometryReader { geometry in
			ZStack {
				// Dimmed backdrop: separates the floating card
				// from the app behind it and keeps hero text
				// from competing with the card's own text.
				// Fades with the card, tap outside dismisses.
				Color.black.opacity(_backdropOpacity)
					.contentShape(Rectangle())
					.ignoresSafeArea()
					.onTapGesture { _dismiss() }

				VStack(spacing: 0) {
					_grabber
					content { then in _dismiss(then: then) }
				}
				// Landscape phone: only ~390pt tall, so the
				// portrait margins (64) would starve the
				// pager; the card takes height-24 and a
				// wider 720 cap. Portrait is unchanged.
				.frame(width: min(geometry.size.width > geometry.size.height ? 720 : 560,
				                  geometry.size.width - 28))
				.frame(height: fixedHeight
					? min(620, geometry.size.height
					      - (geometry.size.width > geometry.size.height ? 24 : 96))
					: nil)
				.frame(maxHeight: min(620, geometry.size.height
					- (geometry.size.width > geometry.size.height ? 24 : 96)))
				// Mostly-opaque backing under Apple's glass:
				// material blur plus a 90% system fill, so
				// every word stays clear over any page while
				// the rim/refraction still reads as glass.
				.background {
					ZStack {
						_shape.fill(.regularMaterial)
						_shape.fill(Color(.systemBackground).opacity(0.90))
					}
				}
				.clipShape(_shape)
				.modifier(_AppleGlassCard())
				.overlay(_shape.strokeBorder(
					Color.primary.opacity(0.14), lineWidth: 0.8))
				.contentShape(_shape)
				.onGeometryChange(for: CGSize.self) { $0.size }
					action: { _cardSize = $0 }
				// Drag zone: the grabber + header strip at
				// the card's top. A card-wide drag would
				// fight the feature list's scroll and the
				// pager's swipe; the top strip carries no
				// buttons, so dragging there moves the
				// whole card while list, pager and footer
				// keep their exact gestures.
				.overlay(alignment: .top) {
					Color.clear
						.frame(height: 96)
						.contentShape(Rectangle())
						.gesture(_dragGesture(container: geometry.size))
						.accessibilityHidden(true)
				}
				.compositingGroup()
				.shadow(color: .black.opacity(0.18), radius: 12, y: 6)
				.scaleEffect(_scale)
				.rotationEffect(.degrees(_tilt))
				.offset(_offset)
				.opacity(_cardOpacity)
			}
			.frame(width: geometry.size.width, height: geometry.size.height)
			.onAppear { _containerHeight = geometry.size.height }
			.onChange(of: geometry.size.height) { _containerHeight = $0 }
		}
		.background(Color.clear)
		.onAppear {
			if _reduceMotion {
				withAnimation(.easeOut(duration: 0.2)) { _appeared = true }
			} else {
				withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
					_appeared = true
				}
			}
		}
	}

	/// Downward travel only counts towards fading while
	/// the finger is actually pulling the card away (or it
	/// is leaving) — a card settled a few points low keeps
	/// its full backdrop and opacity.
	private var _dragProgress: CGFloat {
		guard _leaving || _dragStart != nil else { return 0 }
		return min(max(_dragOffset.height, 0) / 320, 1)
	}

	/// A whisper of tilt while dragging sideways, back to
	/// level on release — part of the elastic feel, capped
	/// so text never reads crooked.
	private var _tilt: Double {
		guard _dragStart != nil, !_reduceMotion else { return 0 }
		return Double(min(max(_dragOffset.width / 220, -1.2), 1.2))
	}

	private var _backdropOpacity: CGFloat {
		guard _appeared else { return 0 }
		return 0.38 * (1 - min(_dragProgress * 1.15, 1))
	}

	private var _cardOpacity: CGFloat {
		guard _appeared else { return 0 }
		if _reduceMotion { return _leaving ? 0 : 1 }
		// Fade only in the last stretch of travel, from
		// the same value during drag and dismissal: no
		// opacity jump when the finger lets go.
		return 1 - max(_dragProgress - 0.55, 0) / 0.45
	}

	private var _scale: CGFloat {
		if _reduceMotion { return 1 }
		// Entrance, plus a barely-there lift while the
		// finger holds the card; both are transform-only.
		let entrance: CGFloat = _appeared ? 1 : 0.94
		return entrance * (_dragStart == nil ? 1 : 1.012)
	}

	private var _offset: CGSize {
		if !_appeared {
			return CGSize(width: 0, height: _reduceMotion ? 0 : 30)
		}
		// Leaving continues from wherever the finger left
		// the card: _dragOffset is animated to the exit
		// point, never reset, so no jump on release.
		return _reduceMotion && _leaving ? .zero : _dragOffset
	}

	private var _grabber: some View {
		// The drag affordance; the gesture itself lives
		// on the top strip overlay (see _dragGesture).
		Capsule()
			.fill(Color.secondary.opacity(0.45))
			.frame(width: 40, height: 5)
			.frame(maxWidth: .infinity)
			.frame(height: 28)
			.accessibilityHidden(true)
	}

	/// On-screen bounds for the centred seat: the whole
	/// card (minus an 8pt margin) stays reachable.
	private func _clamped(_ offset: CGSize,
	                      container: CGSize) -> CGSize {
		let card = _cardSize.width > 0 ? _cardSize : container
		let maxX = max(0, (container.width - card.width) / 2 - 8)
		let maxY = max(0, (container.height - card.height) / 2 - 8)
		return CGSize(
			width: min(max(offset.width, -maxX), maxX),
			height: min(max(offset.height, -maxY), maxY))
	}

	/// Rubber band: inside the bounds the card tracks the
	/// finger 1:1; past them it still follows at a reduced
	/// rate, so the pull feels elastic instead of hitting
	/// a wall, and release springs it back.
	private func _rubberBanded(_ raw: CGSize,
	                           container: CGSize) -> CGSize {
		let clamped = _clamped(raw, container: container)
		return CGSize(
			width: clamped.width + (raw.width - clamped.width) * 0.32,
			height: clamped.height + (raw.height - clamped.height) * 0.32)
	}

	private func _dragGesture(container: CGSize) -> some Gesture {
		// Global coordinates: the card moves with the
		// finger, so local translation would feed back
		// into itself and judder.
		DragGesture(minimumDistance: 4, coordinateSpace: .global)
			.onChanged { value in
				guard !_leaving else { return }
				if _dragStart == nil { _dragStart = _dragOffset }
				let base = _dragStart ?? .zero
				let raw = CGSize(
					width: base.width + value.translation.width,
					height: base.height + value.translation.height)
				// No implicit animation may trail the
				// finger: grabbing mid-entrance/spring
				// snaps that done, then the card tracks
				// the finger exactly.
				var transaction = Transaction()
				transaction.animation = nil
				withTransaction(transaction) {
					_appeared = true
					_dragOffset = _rubberBanded(raw, container: container)
				}
			}
			.onEnded { value in
				let base = _dragStart ?? .zero
				_dragStart = nil
				guard !_leaving else { return }
				let raw = CGSize(
					width: base.width + value.translation.width,
					height: base.height + value.translation.height)
				// A long pull down, or a shorter fast
				// flick down, dismisses; anything else
				// springs elastically to its seat.
				let flick = value.predictedEndTranslation.height
					- value.translation.height
				if raw.height > 190 || (raw.height > 90 && flick > 140) {
					_dismiss(velocity: flick * 4)
					return
				}
				var target = _clamped(raw, container: container)
				// Near the centre it snaps home exactly.
				if hypot(target.width, target.height) < 18 {
					target = .zero
				}
				if _reduceMotion {
					_dragOffset = target
				} else {
					withAnimation(.interpolatingSpring(
						stiffness: 190, damping: 17)) {
						_dragOffset = target
					}
				}
			}
	}

	/// Animate out first; the caller's close/navigation runs
	/// only after the card is gone, so nothing fights the
	/// dismissal for frames.
	private func _dismiss(velocity: CGFloat = 0,
	                      then: (() -> Void)? = nil) {
		guard !_leaving else { return }
		_leaving = true
		let finish = {
			onDismiss()
			then?()
		}
		if _reduceMotion {
			withAnimation(.easeOut(duration: 0.18)) { _dragOffset = .zero }
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finish() }
		} else {
			// Exit downwards from the current position,
			// carrying the finger's velocity into the
			// spring; backdrop and card fade with travel.
			let exitY = max(_containerHeight * 0.72,
			                _dragOffset.height + 320)
			let remaining = max(exitY - _dragOffset.height, 1)
			withAnimation(.interpolatingSpring(
				stiffness: 210, damping: 28,
				initialVelocity: Double(max(velocity, 0) / remaining))) {
				_dragOffset = CGSize(width: _dragOffset.width,
				                     height: exitY)
			}
			let travel = velocity > 900 ? 0.26 : 0.36
			DispatchQueue.main.asyncAfter(deadline: .now() + travel) { finish() }
		}
	}
}

// MARK: - Paged What's New content

/// Full (unscrolled) height of a page's feature list, so
/// the card can size to its content instead of stretching
/// to a fixed height with empty space under short notes.
private struct _PagerContentHeightKey: PreferenceKey {
	static var defaultValue: CGFloat = 0
	static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
		value = max(value, nextValue())
	}
}


/// Live fractional page for the dots, isolated in its own
/// observable so a scroll tick re-renders only the tiny
/// dots row — never the pager, pages or card shell. That
/// isolation is what keeps finger-following dots free:
/// TabView never exposed its scroll offset, so the dots
/// could only jump after a page settled (Mustafa's
/// 2027-01-02 screenshot: Fixes page showing, first dot
/// still lit). The paging ScrollView + scroll geometry
/// feed the exact fractional page instead.
private final class _PagerDotsModel: ObservableObject {
	@Published private(set) var fractionalPage: CGFloat = 0
	/// False until geometry has measured this pager (and
	/// after a programmatic jump on systems without the
	/// geometry feed): dots then read the settled page.
	@Published private(set) var isLive = false

	func update(fractionalPage value: CGFloat, count: Int) {
		let clamped = min(max(value, 0), CGFloat(max(count - 1, 0)))
		guard !isLive || abs(clamped - fractionalPage) >= 0.0005
		else { return }
		fractionalPage = clamped
		isLive = true
	}

	func invalidate() {
		if isLive { isLive = false }
	}
}

/// Feeds the exact fractional page from scroll geometry
/// (iOS 18+). visibleRect is in content coordinates and
/// pages are exactly one container wide with no spacing,
/// so minX / container width is the fractional page in
/// both LTR and RTL. Older systems keep settled dots.
private struct _PagerGeometryFeed: ViewModifier {
	let model: _PagerDotsModel
	let count: Int
	func body(content: Content) -> some View {
		if #available(iOS 18.0, *) {
			content.onScrollGeometryChange(for: CGFloat.self) { geometry in
				geometry.containerSize.width > 0
					? geometry.visibleRect.minX
						/ geometry.containerSize.width
					: 0
			} action: { _, fractional in
				model.update(fractionalPage: fractional, count: count)
			}
		} else {
			content
		}
	}
}

private struct _WhatsNewPager: View, Equatable {
	/// The pager is the heavy subtree (scroll + pages);
	/// the card shell re-renders on every drag frame, so
	/// equality on the content inputs lets SwiftUI skip
	/// rebuilding it while the card moves. Internal page
	/// state still updates normally.
	static func == (lhs: _WhatsNewPager, rhs: _WhatsNewPager) -> Bool {
		lhs.version == rhs.version
			&& lhs.subtitle == rhs.subtitle
			&& lhs.notes == rhs.notes
			&& lhs.landscape == rhs.landscape
			&& lhs.showIcon == rhs.showIcon
	}

	let version: String
	let subtitle: String
	let notes: String
	/// Explicit (not environment) so rotation changes the
	/// pager's equality and its layout actually rebuilds.
	let landscape: Bool
	/// The update card carries the Freeside-style header
	/// (icon + title + version) above the pager, so the
	/// pager's own icon would duplicate it there. The
	/// post-update card keeps it.
	var showIcon: Bool = true
	let onTryIt: (_Feature) -> Void
	/// Parsed once when the card is built — paging and
	/// re-renders never re-parse the notes.
	private let _pages: [_Page]

	init(version: String, subtitle: String, notes: String,
	     landscape: Bool = false, showIcon: Bool = true,
	     onTryIt: @escaping (_Feature) -> Void) {
		self.version = version
		self.subtitle = subtitle
		self.notes = notes
		self.landscape = landscape
		self.showIcon = showIcon
		self.onTryIt = onTryIt
		_pages = _NotesParser.pages(from: notes)
	}

	@State private var _page = 0
	/// Travel direction of the last page change (+1 forward,
	/// -1 back), captured in the selection binding itself so
	/// the header transition already knows which way the
	/// finger went when the new page first renders.
	@State private var _direction = 1
	/// False until the card has landed, so the first page's
	/// rows get the same staggered reveal as every page
	/// swiped to afterwards.
	@State private var _revealed = false
	/// Live fractional page for the dots (see model above)
	/// and the paging scroll position they jump to.
	@StateObject private var _dotsModel = _PagerDotsModel()
	@State private var _scrollID: Int?
	@Environment(\.accessibilityReduceMotion) private var _reduceMotion

	private var _pageBinding: Binding<Int> {
		Binding(
			get: { _page },
			set: { newPage in
				guard newPage != _page else { return }
				_direction = newPage > _page ? 1 : -1
				_page = newPage
			})
	}
	/// Tallest measured page content so far. Monotonic, so
	/// swiping to a shorter page (or TabView dropping a
	/// page) never makes the card jump smaller mid-swipe.
	@State private var _measuredContentHeight: CGFloat = 0
	private var _isLandscape: Bool { landscape }

	/// Ideal list height: the measured content once known,
	/// a text-length estimate before first layout. The
	/// frame's minHeight lets the card's height cap shrink
	/// this (the list scrolls); maxHeight = ideal stops a
	/// short page stretching the card with empty space.
	private var _contentIdealHeight: CGFloat {
		_measuredContentHeight > 0
			? _measuredContentHeight
			: _estimatedContentHeight
	}

	private var _estimatedContentHeight: CGFloat {
		let pages = _pages
		guard !pages.isEmpty else {
			let lines = max(2, Int(ceil(Double(notes.count) / 40)))
			return CGFloat(lines * 20 + 32)
		}
		let columns = _isLandscape ? 2 : 1
		let spacing: CGFloat = _isLandscape ? 14 : 22
		var tallest: CGFloat = 0
		for page in pages {
			let split = (page.features.count + columns - 1) / columns
			for column in 0..<columns {
				let rows = page.features
					.dropFirst(column * split).prefix(split)
				guard !rows.isEmpty else { continue }
				var height = rows.reduce(CGFloat(0)) {
					$0 + _estimatedRowHeight($1)
				}
				height += spacing * CGFloat(rows.count - 1)
				tallest = max(tallest, height)
			}
		}
		// List top/bottom padding (see _columns).
		return tallest + (_isLandscape ? 10 : 18)
	}

	private func _estimatedRowHeight(_ feature: _Feature) -> CGFloat {
		// Text column is narrower when a Try It pill sits
		// beside it; characters-per-line follows from that.
		let hasTryIt = feature.destination != nil
		let titleLines = max(1, Int(ceil(
			Double(feature.title.count) / (hasTryIt ? 21 : 29))))
		let detailLines = feature.detail.isEmpty ? 0 : max(1, Int(ceil(
			Double(feature.detail.count) / (hasTryIt ? 25 : 34))))
		let text = CGFloat(titleLines * 22 + detailLines * 20)
			+ (detailLines > 0 ? 3 : 0)
		return max(34, text)
	}

	var body: some View {
		let pages = _pages
		VStack(spacing: 0) {
			_header(pages: pages)
			if pages.isEmpty {
				ScrollView(showsIndicators: false) {
					let englishNotes = notes.components(separatedBy: .newlines).filter { line in
						let lower = line.lowercased()
						let internalMarkers = ["circleci", "pipeline ", "(pipeline", "github actions", "stable release, built", "built by", "from `main`", "unsigned ipa", "sign it with your own certificate", "sha256", "asset:", "merge commit", "staging branch"]
						return !line.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
							&& !internalMarkers.contains { lower.contains($0) }
					}.joined(separator: "\n")
					MarkdownView(text: englishNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
						? "This update includes fixes and improvements."
						: englishNotes)
						.foregroundStyle(.secondary)
						.frame(maxWidth: .infinity, alignment: .leading)
						.padding(.horizontal, 24)
						.padding(.bottom, 16)
						.background {
							GeometryReader { proxy in
								Color.clear.preference(
									key: _PagerContentHeightKey.self,
									value: proxy.size.height)
							}
						}
				}
				.frame(minHeight: min(56, _contentIdealHeight),
				       idealHeight: _contentIdealHeight,
				       maxHeight: _contentIdealHeight)
			} else {
				_pager(pages: pages)
				// Height to content: ideal/max are the
				// tallest page's real list height, so a
				// short update gets a short card with no
				// empty middle; minHeight is the floor the
				// card's height cap can squeeze to, where
				// the list simply scrolls.
				.frame(minHeight: min(_isLandscape ? 72 : 120,
				                      _contentIdealHeight),
				       idealHeight: _contentIdealHeight,
				       maxHeight: _contentIdealHeight)
				_dots(count: pages.count)
			}
		}
		.onPreferenceChange(_PagerContentHeightKey.self) { height in
			if height > _measuredContentHeight + 1 {
				_measuredContentHeight = height
			}
		}
		.onAppear {
			if _reduceMotion {
				_revealed = true
			} else {
				DispatchQueue.main.asyncAfter(
					deadline: .now() + 0.18) { _revealed = true }
			}
		}
		.onChange(of: _page) { _ in
			// A soft tick as each page lands — the same
			// selection feedback iOS gives its own pagers.
			UISelectionFeedbackGenerator().selectionChanged()
		}
		.onChange(of: notes) { _ in
			_measuredContentHeight = 0
			_dotsModel.invalidate()
		}
		.onChange(of: landscape) { _ in _measuredContentHeight = 0 }
	}


	/// Paging scroll on iOS 17+: real scroll physics and,
	/// via the geometry feed, a live fractional page for
	/// the dots. iOS 16 keeps TabView paging (settled dots
	/// only — it exposes no offset to follow).
	@ViewBuilder
	private func _pager(pages: [_Page]) -> some View {
		if #available(iOS 17.0, *) {
			ScrollView(.horizontal, showsIndicators: false) {
				LazyHStack(alignment: .top, spacing: 0) {
					ForEach(Array(pages.enumerated()),
					        id: \.offset) { index, page in
						_pageView(page,
						          isActive: index == _page && _revealed)
							.containerRelativeFrame(.horizontal)
							.frame(maxHeight: .infinity)
							.id(index)
					}
				}
				.scrollTargetLayout()
			}
			.scrollTargetBehavior(.viewAligned)
			.scrollPosition(id: $_scrollID)
			.modifier(_PagerGeometryFeed(
				model: _dotsModel, count: pages.count))
			.onAppear {
				if _scrollID == nil { _scrollID = _page }
			}
			.onChange(of: _scrollID) { id in
				// A swipe landed on a new page: header,
				// rows and haptic follow the settled page
				// (the dots already tracked the finger).
				guard let id, id != _page,
				      pages.indices.contains(id) else { return }
				_direction = id > _page ? 1 : -1
				_page = id
			}
		} else {
			TabView(selection: _pageBinding) {
				ForEach(Array(pages.enumerated()),
				        id: \.offset) { index, page in
					_pageView(page,
					          isActive: index == _page && _revealed)
						.tag(index)
				}
			}
			.tabViewStyle(.page(indexDisplayMode: .never))
		}
	}

	private func _header(pages: [_Page]) -> some View {
		let kind = pages.indices.contains(_page) ? pages[_page].kind : .whatsNew
		return VStack(spacing: _isLandscape ? 2 : 6) {
			if showIcon {
				Image.currentAppIcon.appIconStyle(size: _isLandscape ? 34 : 56)
			}
			// Title + subtitle travel with the swipe: the new
			// page's header slides in from the side the finger
			// came from while the old one leaves the other way,
			// instead of snapping in place mid-gesture.
			VStack(spacing: _isLandscape ? 2 : 6) {
				HStack(spacing: 8) {
					Image(systemName: kind.icon)
						.font(.wasm(size: _isLandscape ? 17 : 22, weight: .semibold))
					Text(verbatim: kind.title)
						.font(.wasm(size: _isLandscape ? 21 : 28, weight: .bold))
						.lineLimit(1)
						.minimumScaleFactor(0.75)
				}
				Text(verbatim: kind == .whatsNew ? subtitle : kind.subtitle)
					.font(.wasm(.subheadline))
					.foregroundStyle(.secondary)
					.lineLimit(_isLandscape ? 1 : 2)
					.multilineTextAlignment(.center)
			}
			.id(kind)
			.transition(_reduceMotion
				? .opacity
				: .asymmetric(
					insertion: .move(edge: _direction > 0 ? .trailing : .leading)
						.combined(with: .opacity),
					removal: .move(edge: _direction > 0 ? .leading : .trailing)
						.combined(with: .opacity)))
			.animation(_reduceMotion
				? .easeOut(duration: 0.2)
				: .spring(response: 0.45, dampingFraction: 0.86),
				value: _page)
		}
		.padding(.horizontal, 24)
		.padding(.top, _isLandscape ? 2 : 8)
		.padding(.bottom, _isLandscape ? 4 : 10)
	}

	private func _pageView(_ page: _Page, isActive: Bool) -> some View {
		// Always scroll the feature list. Row count alone
		// cannot prove a page fits: long titles/details,
		// Dynamic Type and the pinned footer can clip even
		// a three-row page, and clipped text with no scroll
		// is unreachable. Vertical scrolling inside the
		// horizontal pager keeps every row and Try It pill
		// reachable in portrait and landscape.
		let columns = _isLandscape ? 2 : 1
		return ScrollView(showsIndicators: true) {
			_columns(page, columns: columns, isActive: isActive)
				.background {
					GeometryReader { proxy in
						Color.clear.preference(
							key: _PagerContentHeightKey.self,
							value: proxy.size.height)
					}
				}
		}
		// The incoming page settles from a whisper smaller
		// as it becomes current; the outgoing one eases
		// back — depth without any layout work.
		.scaleEffect(_reduceMotion || isActive ? 1 : 0.97)
		.animation(_reduceMotion ? nil
			: .spring(response: 0.45, dampingFraction: 0.86),
			value: isActive)
	}

	private func _columns(_ page: _Page, columns: Int, isActive: Bool) -> some View {
		let split = (page.features.count + columns - 1) / columns
		return HStack(alignment: .top, spacing: 20) {
			ForEach(0..<columns, id: \.self) { column in
				VStack(alignment: .leading, spacing: _isLandscape ? 14 : 22) {
					ForEach(Array(page.features.dropFirst(column * split).prefix(split).enumerated()),
					        id: \.element.id) { rowIndex, feature in
						_row(feature, isActive: isActive,
						     revealIndex: column * split + rowIndex)
					}
				}
				.frame(maxWidth: .infinity, alignment: .leading)
			}
		}
		.padding(.horizontal, 24)
		.padding(.top, 4)
		.padding(.bottom, _isLandscape ? 6 : 14)
	}

	private func _row(_ feature: _Feature, isActive: Bool, revealIndex: Int) -> some View {
		HStack(alignment: .top, spacing: 16) {
			Image(systemName: feature.icon)
				.font(.wasm(size: 25, weight: .regular))
				.frame(width: 32)
				.padding(.top, 2)
			VStack(alignment: .leading, spacing: 3) {
				Text(verbatim: feature.title)
					.font(.wasm(.body).weight(.semibold))
					.fixedSize(horizontal: false, vertical: true)
				if !feature.detail.isEmpty {
					Text(verbatim: feature.detail)
						.font(.wasm(.subheadline))
						.foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
			if feature.destination != nil {
			Button {
				onTryIt(feature)
			} label: {
				Text(verbatim: "Try It")
					.font(.wasm(.footnote).weight(.semibold))
					.lineLimit(1)
					.minimumScaleFactor(0.8)
					.padding(.horizontal, 10)
					.padding(.vertical, 7)
					.wasmGlassButton(corner: 15, flat: true)
			}
			.buttonStyle(.plain)
			.accessibilityLabel(String(format: "Try It: %@", feature.title))
			}
		}
		// Staggered reveal: rows rise and fade in one after
		// another as their page becomes current, and soften
		// as it leaves. Transform + opacity only, capped
		// delay so a long page never feels slow to arrive.
		.opacity(_reduceMotion || isActive ? 1 : 0.25)
		.offset(y: _reduceMotion || isActive ? 0 : 14)
		.animation(_reduceMotion ? nil
			: .spring(response: 0.5, dampingFraction: 0.85)
				.delay(min(Double(revealIndex) * 0.045, 0.27)),
			value: isActive)
	}

	private func _dots(count: Int) -> some View {
		_PagerDotsHost(model: _dotsModel) { fractional, isLive in
			// Live while swiping: each dot's stretch and
			// brightness follow how close the fractional
			// page is to it, so the capsule glides and
			// hands over mid-swipe instead of jumping
			// when the page settles. Settled (or no
			// geometry feed): the current page, springing
			// between pages on a dot tap.
			let position = isLive ? fractional : CGFloat(_page)
			return HStack(spacing: 2) {
				ForEach(0..<count, id: \.self) { index in
					let closeness = max(0, 1 - abs(position - CGFloat(index)))
					Button {
						_jump(to: index)
					} label: {
						Capsule()
							.fill(Color.primary.opacity(
								0.25 + 0.6 * closeness))
							.frame(width: 7 + 15 * closeness,
							       height: 7)
							// A real tap target around the
							// small capsule — 7pt dots were
							// nearly impossible to hit.
							.frame(width: 30, height: 22)
							.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
					.accessibilityLabel("Page \(index + 1) of \(count)")
					.accessibilityAddTraits(
						index == _page ? [.isSelected] : [])
				}
			}
			// Settled-page spring only; live values arrive
			// per scroll tick and must not be re-animated.
			.animation(_reduceMotion || isLive ? nil
				: .spring(response: 0.45, dampingFraction: 0.82),
				value: _page)
			.padding(.vertical, _isLandscape ? 0 : 1)
		}
	}

	/// Dot tap: jump the pager itself (animated scroll on
	/// iOS 17+, TabView selection on iOS 16). The geometry
	/// feed tracks the animated scroll, so the dots glide
	/// with it; without the feed they spring on _page.
	private func _jump(to index: Int) {
		guard index != _page else { return }
		_direction = index > _page ? 1 : -1
		if _reduceMotion {
			_dotsModel.invalidate()
			_page = index
			_scrollID = index
		} else {
			withAnimation(.spring(
				response: 0.5, dampingFraction: 0.86)) {
				_page = index
				_scrollID = index
			}
		}
	}
}

/// Observes the dots model in isolation: only this tiny
/// host (and the dots it builds) re-renders while the
/// pager is swiping, never the pages behind it.
private struct _PagerDotsHost<Content: View>: View {
	@ObservedObject var model: _PagerDotsModel
	@ViewBuilder var content: (CGFloat, Bool) -> Content
	var body: some View {
		content(model.fractionalPage, model.isLive)
	}
}

/// Watusi's full-width primary button: black in light mode,
/// white in dark (Continue), or the standing green glass for
/// the actual update action. Flat fill — no shadow to animate.
private struct _PrimaryButton: View {
	let title: String
	var trailing: String? = nil
	var green: Bool = false
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			HStack(spacing: 10) {
				Spacer(minLength: 0)
				Text(verbatim: title)
					.font(.wasm(.headline))
					.lineLimit(1)
					.minimumScaleFactor(0.8)
				if let trailing {
					Text(verbatim: trailing)
						.font(.wasm(.footnote).weight(.semibold))
						.lineLimit(1)
						.minimumScaleFactor(0.7)
						.opacity(0.85)
				}
				Spacer(minLength: 0)
			}
			.frame(maxWidth: .infinity)
			.frame(minHeight: 56)
			// The exact Home glass: clear interactive glass
			// driven by the transparency slider. UPDATE uses
			// Home's green signal tone; Continue is the dark
			// glass tone with white text, harmonious in both
			// modes. No parallel material invented here.
			.modifier(_PrimaryFill(green: green))
			.foregroundStyle(green ? Color.white : Color(.systemBackground))
		}
		.buttonStyle(PressableStyle(scale: 0.98))
	}
}

/// Primary fill: Continue (green) is Apple's clear
/// Liquid Glass over the strong green signal wash —
/// vivid and readable, never the pale flat grey it
/// shipped as; other primaries keep the flat
/// black/white capsule.
private struct _PrimaryFill: ViewModifier {
	let green: Bool
	func body(content: Content) -> some View {
		if green {
			content.wasmGlassButton(corner: 27, tone: .updateGreen)
		} else {
			content.background(Capsule(style: .continuous).fill(Color.primary))
		}
	}
}

/// Secondary card action (Later / Install options):
/// flat glass capsule, same height family as the primary.
/// Flat, not live glass — it sits inside the card's one
/// glass surface, and glass-on-glass per button was a
/// backdrop pass per frame while dragging/paging.
private struct _SecondaryButton: View {
	let title: String
	var icon: String? = nil
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			_SecondaryLabel(title: title, icon: icon)
		}
			.buttonStyle(PressableStyle(scale: 0.98))
	}

}

/// Capsule split out so a Menu can use it as its label
/// without nesting a Button inside the Menu.
private struct _SecondaryLabel: View {
	let title: String
	var icon: String? = nil

	var body: some View {
		HStack(spacing: 7) {
			if let icon {
				Image(systemName: icon)
					.font(.wasm(.subheadline).weight(.semibold))
			}
			Text(verbatim: title)
				.font(.wasm(.headline))
				.lineLimit(1)
				.minimumScaleFactor(0.75)
		}
		.frame(maxWidth: .infinity)
		.frame(minHeight: 52)
		.wasmGlassButton(corner: 25, flat: true)
	}
}

// MARK: - Update card

struct SelfUpdateSheet: View {
	let release: SelfUpdateRelease
	var offersReminders: Bool = true
	/// Overlay presentation has no sheet to dismiss: the presenter
	/// clears its state here. Falls back to sheet dismiss if a
	/// legacy sheet call site ever returns.
	var onClose: (() -> Void)? = nil

	@ObservedObject private var _manager = SelfUpdateManager.shared
	@Environment(\.dismiss) private var dismiss
	@Environment(\.verticalSizeClass) private var _verticalSizeClass
	private var _isLandscape: Bool { _verticalSizeClass == .compact }

	/// Footer/header inputs that cost real work — a disk
	/// stat for the cached IPA, a certificate lookup, a
	/// DateFormatter — cached instead of recomputed on
	/// every swipe-down frame (the card shell re-renders
	/// per frame while dragging; these used to run inside
	/// it). Refreshed when the phase or release changes,
	/// which is exactly when any of them can change.
	@State private var _subtitle: String
	@State private var _hasDownloadedIPA: Bool
	@State private var _certLabel: String?
	@State private var _certHealthy: Bool
	@State private var _showVPNButton: Bool

	init(release: SelfUpdateRelease, offersReminders: Bool = true,
	     onClose: (() -> Void)? = nil) {
		self.release = release
		self.offersReminders = offersReminders
		self.onClose = onClose
		__subtitle = State(initialValue: Self._makeSubtitle(release))
		__hasDownloadedIPA = State(initialValue:
			SelfUpdateManager.shared.hasDownloadedIPA(for: release))
		__certLabel = State(initialValue: Self._makeCertLabel())
		__certHealthy = State(initialValue: Self._makeCertHealthy())
		__showVPNButton = State(initialValue: Self._makeShowVPNButton())
	}

	/// Freeside-style status line under the header:
	/// "Certificate healthy • 65 days left", honest when
	/// the certificate is revoked, expired or missing.
	private static func _makeCertLabel() -> String? {
		guard let cert = SelfUpdateManager.shared.resolvedCertificate() else {
			return "No signing certificate selected"
		}
		if cert.revoked { return "Certificate revoked" }
		guard let expiration = cert.expiration else {
			return String(format: "Signing certificate: %@",
			              cert.nickname ?? "Selected certificate")
		}
		let days = Calendar.current.dateComponents(
			[.day], from: .now, to: expiration).day ?? 0
		if days < 0 { return "Certificate expired" }
		return String(format: "Certificate healthy • %d days left", days)
	}

	private static func _makeCertHealthy() -> Bool {
		guard let cert = SelfUpdateManager.shared.resolvedCertificate(),
		      !cert.revoked, let expiration = cert.expiration else {
			return false
		}
		return expiration > .now
	}

	private static func _makeShowVPNButton() -> Bool {
		SelfUpdateManager.shared.method == .idevice
			&& InstallConnection.current == .localDevVPN
	}

	private func _refreshCachedInputs() {
		_subtitle = Self._makeSubtitle(release)
		_hasDownloadedIPA = _manager.hasDownloadedIPA(for: release)
		_certLabel = Self._makeCertLabel()
		_certHealthy = Self._makeCertHealthy()
		_showVPNButton = Self._makeShowVPNButton()
	}

	private var _isWorking: Bool {
		switch _manager.phase {
		case .downloading, .importing, .signing, .installing, .done, .signedReady: true
		case .idle, .failed: false
		}
	}

	private var _isCancellable: Bool {
		switch _manager.phase {
		case .downloading, .importing, .signing: true
		default: false
		}
	}

	private var _title: String {
		switch release.change {
		case .update: _isWorking ? "Updating" : "Update Available"
		case .reinstall: _isWorking ? "Reinstalling" : "Reinstall"
		case .downgrade: _isWorking ? "Downgrading" : "Downgrade"
		}
	}

	/// English only card: pin date/size formatting to
	/// en_US explicitly — the layout-direction override
	/// alone left Arabic month names / numerals here
	/// when the app language is Arabic.
	static func englishSize(_ bytes: Int64) -> String {
		// ByteCountFormatter follows the process locale
		// (Arabic units/numerals in Arabic mode), so
		// format the file size in English directly.
		let units = ["bytes", "KB", "MB", "GB", "TB"]
		var value = Double(bytes)
		var unit = 0
		while value >= 1000, unit < units.count - 1 {
			value /= 1000
			unit += 1
		}
		if unit == 0 { return "\(bytes) bytes" }
		let text = value >= 100
			? String(format: "%.0f", value)
			: String(format: "%.1f", value)
		return "\(text) \(units[unit])"
	}

	private static func _makeSubtitle(_ release: SelfUpdateRelease) -> String {
		var parts = [String(format: "Version %@", release.version)]
		if let date = release.publishedAt {
			let formatter = DateFormatter()
			formatter.locale = Locale(identifier: "en_US")
			formatter.dateStyle = .medium
			formatter.timeStyle = .none
			parts.append(formatter.string(from: date))
		}
		if release.assetSize > 0 {
			parts.append(Self.englishSize(release.assetSize))
		}
		return parts.joined(separator: " • ")
	}

	private var _failure: String? {
		if case .failed(let message) = _manager.phase { message } else { nil }
	}

	private func _close() {
		if let onClose { onClose() } else { dismiss() }
	}

	/// Hide, don't cancel: browse normally while the update
	/// continues behind the floating pill, tap it to reopen.
	private func _hide() {
		_manager.hideCard(release)
		_close()
	}

	var body: some View {
		_FloatingGlassCard(onDismiss: {
			// Done has nothing left to hide behind a pill:
			// closing it ends the flow instead of leaving a
			// pill that reopens the finished card forever.
			if _manager.phase == .done {
				_manager.endFlow()
				_close()
			} else if _isWorking { _hide() } else { _close() }
		}) { dismissCard in
			if _isWorking {
				_workingContent(dismissCard: dismissCard)
			} else {
				_offerContent(dismissCard: dismissCard)
			}
		}
		.environment(\.layoutDirection, .leftToRight)
		.environment(\.locale, Locale(identifier: "en_US"))
		.onAppear { _manager.setShown(true) }
		.onDisappear { _manager.setShown(false) }
		.onChange(of: _manager.phase) { phase in
			// Download progress ticks the phase many times
			// a second; the cached inputs cannot change
			// mid-download and the footer is not shown.
			if case .downloading = phase { return }
			_refreshCachedInputs()
		}
		.onChange(of: release.id) { _ in _refreshCachedInputs() }
	}

	private func _offerContent(
		dismissCard: @escaping (@escaping () -> Void) -> Void
	) -> some View {
		VStack(spacing: 0) {
			_freesideHeader
			_WhatsNewPager(
				version: release.version,
				subtitle: _subtitle,
				notes: release.notes,
				landscape: _isLandscape,
				showIcon: false
			) { feature in
				dismissCard { feature.destination?.open() }
			}
			.equatable()
			_footer(dismissCard: dismissCard)
				.fixedSize(horizontal: false, vertical: true)
				.padding(.horizontal, 20)
				.padding(.bottom, 14)
		}
	}

	/// Freeside install-card header, Wasmio identity
	/// (owner-approved mockup 2027-01-02): app icon,
	/// "Wasmio X is available", version • size, bundle
	/// ID, then the centred certificate status line.
	/// The What's New pager and every action stay below.
	private var _freesideTitle: String {
		switch release.change {
		case .update: String(format: "Wasmio %@ is available", release.version)
		case .reinstall: String(format: "Reinstall Wasmio %@", release.version)
		case .downgrade: String(format: "Downgrade to Wasmio %@", release.version)
		}
	}

	private var _freesideHeader: some View {
		VStack(spacing: _isLandscape ? 4 : 10) {
			HStack(alignment: .center, spacing: 14) {
				Image.currentAppIcon
					.appIconStyle(size: _isLandscape ? 44 : 62)
				VStack(alignment: .leading, spacing: 2) {
					Text(verbatim: _freesideTitle)
						.font(.wasm(size: _isLandscape ? 19 : 23,
						            weight: .bold))
						.lineLimit(2)
						.minimumScaleFactor(0.75)
						.fixedSize(horizontal: false, vertical: true)
					Text(verbatim: _subtitle)
						.font(.wasm(.subheadline))
						.foregroundStyle(.secondary)
						.lineLimit(1)
						.minimumScaleFactor(0.8)
					if !_isLandscape {
						Text(verbatim: Bundle.main.bundleIdentifier
						     ?? "io.wasmsign.ios")
							.font(.wasm(.footnote))
							.foregroundStyle(.secondary)
							.lineLimit(1)
					}
				}
				.frame(maxWidth: .infinity, alignment: .leading)
			}
			if let _certLabel {
				Text(verbatim: _certLabel)
					.font(.wasm(.subheadline).weight(.semibold))
					.foregroundStyle(_certHealthy ? _watusiGreen : .orange)
					.multilineTextAlignment(.center)
					.lineLimit(1)
					.minimumScaleFactor(0.8)
			}
		}
		.padding(.horizontal, 24)
		.padding(.top, _isLandscape ? 2 : 10)
		.padding(.bottom, _isLandscape ? 2 : 6)
	}

	private func _workingContent(
		dismissCard: @escaping (@escaping () -> Void) -> Void
	) -> some View {
		// Buttons are pinned inside the card and only the
		// progress middle scrolls/shrinks. Previously this
		// state sized to content under a 620pt cap, so the
		// Hide button overflowed and showed as a clipped
		// grey bar at the card's bottom edge.
		VStack(spacing: 0) {
			VStack(spacing: 4) {
				Text(verbatim: _title)
					.font(.wasm(size: 26, weight: .bold))
					.lineLimit(1)
					.minimumScaleFactor(0.8)
				Text(verbatim: _subtitle)
					.font(.wasm(.subheadline))
					.foregroundStyle(.secondary)
					.lineLimit(1)
					.minimumScaleFactor(0.8)
			}
			.padding(.top, 4)
			ScrollView(showsIndicators: false) {
				SelfUpdateProgressView(release: release)
					.equatable()
			}
			// Height to content, same rule as the offer
			// card: progress content is ~420pt tall, so
			// that is the ideal/max — no empty stretch —
			// and the height cap can squeeze it to the
			// floor, where it scrolls, buttons pinned.
			.frame(minHeight: 180, idealHeight: 420, maxHeight: 420)
			VStack(spacing: 8) {
				_PrimaryButton(title: _manager.phase == .done ? "Close" : "Hide") {
					// Captured before dismissal: onDismiss ends
					// a done flow first, so re-reading the phase
					// in the completion would hide it instead.
					let wasDone = _manager.phase == .done
					dismissCard {
						if wasDone {
							_manager.endFlow()
						} else {
							_manager.hideCard(release)
						}
					}
				}
				if _isCancellable {
					Button { _manager.endFlow() } label: {
						Text(verbatim: "Cancel")
							.frame(minHeight: 32)
					}
					.font(.wasm(.subheadline).weight(.semibold))
					.foregroundStyle(.secondary)
				}
			}
			.fixedSize(horizontal: false, vertical: true)
			.padding(.top, 10)
			.padding(.bottom, 16)
		}
		.padding(.horizontal, 24)
	}

	private func _footer(
		dismissCard: @escaping (@escaping () -> Void) -> Void
	) -> some View {
		// Equatable on plain cached inputs: while the card
		// is swiped down the shell re-renders per frame,
		// and the footer (two ViewThatFits measuring every
		// candidate, glass buttons) is skipped entirely
		// instead of rebuilt under the finger.
		_OfferFooter(
			release: release,
			landscape: _isLandscape,
			offersReminders: offersReminders,
			failure: _failure,
			signedReady: _manager.phase == .signedReady,
			hasDownloadedIPA: _hasDownloadedIPA,
			showVPNButton: _showVPNButton,
			certLabel: _certLabel,
			dismissCard: dismissCard
		)
		.equatable()
	}
}

/// The update card's footer. Plain-value inputs only (the
/// expensive ones cached by SelfUpdateSheet), so Equatable
/// can skip it while the card moves; actions go through
/// the shared manager directly.
private struct _OfferFooter: View, Equatable {
	static func == (lhs: _OfferFooter, rhs: _OfferFooter) -> Bool {
		lhs.release == rhs.release
			&& lhs.landscape == rhs.landscape
			&& lhs.offersReminders == rhs.offersReminders
			&& lhs.failure == rhs.failure
			&& lhs.signedReady == rhs.signedReady
			&& lhs.hasDownloadedIPA == rhs.hasDownloadedIPA
			&& lhs.showVPNButton == rhs.showVPNButton
			&& lhs.certLabel == rhs.certLabel
	}

	let release: SelfUpdateRelease
	let landscape: Bool
	let offersReminders: Bool
	let failure: String?
	let signedReady: Bool
	let hasDownloadedIPA: Bool
	let showVPNButton: Bool
	let certLabel: String?
	let dismissCard: (@escaping () -> Void) -> Void

	private var _manager: SelfUpdateManager { .shared }

	private var _actionTitle: String {
		switch release.change {
		case .update: String(format: "Update to %@", release.version)
		case .reinstall: String(format: "Reinstall %@", release.version)
		case .downgrade: String(format: "Downgrade to %@", release.version)
		}
	}

	var body: some View {
		VStack(spacing: landscape ? 6 : 10) {
			if signedReady {
				Label {
					Text(verbatim: "Downloaded and signed with your remembered certificate. Set up pairing in Installation settings, then try again. Signed copies are deleted after use, the downloaded update stays cached for retries, and nothing stays in the Library.")
				} icon: {
					Image(systemName: "checkmark.circle.fill")
				}
				.font(.wasm(.footnote))
				.foregroundStyle(.green)
				.fixedSize(horizontal: false, vertical: true)
				.frame(maxWidth: .infinity, alignment: .leading)
			}
			if let failure {
				Label { Text(verbatim: failure) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
					.font(.wasm(.footnote))
					.foregroundStyle(.red)
					.fixedSize(horizontal: false, vertical: true)
					.frame(maxWidth: .infinity, alignment: .leading)
				if hasDownloadedIPA {
					Label { Text(verbatim: "The update is already downloaded. Try Again installs it again without downloading it again.") } icon: { Image(systemName: "checkmark.circle.fill") }
						.font(.wasm(.footnote))
						.foregroundStyle(.green)
						.fixedSize(horizontal: false, vertical: true)
						.frame(maxWidth: .infinity, alignment: .leading)
				}
				if showVPNButton {
					Button(action: LoopbackVPN.connect) { Text(verbatim: "Connect to LocalDevVPN") }
						.font(.wasm(.subheadline).weight(.semibold))
						.foregroundStyle(_watusiGreen)
				}
			}
			// Certificate status lives in the Freeside
			// header now; certLabel stays an Equatable
			// input so the footer refreshes with it.

			// Owner's button set (2027-01-02): Update,
			// Later, Install options — and NO Download
			// button. Everything else the card used to
			// spread across three rows (Previous Versions,
			// Hide, Ignore This Version, Open Release)
			// lives inside Install options, so nothing is
			// lost and nothing overlaps or clips.
			_PrimaryButton(
				title: failure == nil ? _actionTitle : "Try Again",
				trailing: failure != nil && hasDownloadedIPA
					? "Downloaded"
					: release.assetSize > 0
						? SelfUpdateSheet.englishSize(release.assetSize)
						: nil,
				green: true
			) {
				_manager.beginUpdate(to: release)
			}

			HStack(spacing: 10) {
				_SecondaryButton(title: "Later") {
					dismissCard {}
				}
				Menu {
					Button {
						dismissCard {
							AppNavigationManager.shared.openSettings(
								SettingsRoute(page: .selfUpdates,
								              focus: "All Versions"))
						}
					} label: {
						Label { Text(verbatim: "Previous Versions") }
							icon: { Image(systemName: "clock.arrow.circlepath") }
					}
					Button {
						dismissCard { _manager.hideCard(release) }
					} label: {
						Label { Text(verbatim: "Hide") }
							icon: { Image(systemName: "eye.slash") }
					}
					if offersReminders, failure == nil {
						Button(role: .destructive) {
							dismissCard { _manager.ignore(release.tag) }
						} label: {
							Label { Text(verbatim: "Ignore This Version") }
								icon: { Image(systemName: "bell.slash") }
						}
					}
					if let url = release.releaseURL {
						Link(destination: url) {
							Label { Text(verbatim: "Open Release") }
								icon: { Image(systemName: "safari") }
						}
					}
				} label: {
					_SecondaryLabel(title: "Install options", icon: "slider.horizontal.3")
				}
				.frame(maxWidth: .infinity)
			}
			.fixedSize(horizontal: false, vertical: true)
		}
	}
}

// MARK: - Post-update card

/// The same floating glass What's New card, shown once on
/// first launch after updating. Continue closes it; Try It
/// and Previous Versions navigate after it is gone.
struct PostUpdateSheet: View {
	let info: PostUpdateInfo
	var onClose: (() -> Void)? = nil
	@Environment(\.dismiss) private var dismiss
	@Environment(\.verticalSizeClass) private var _verticalSizeClass

	var body: some View {
		_FloatingGlassCard(onDismiss: { _close() }) { dismissCard in
			VStack(spacing: 0) {
				_WhatsNewPager(
					version: info.version,
					subtitle: String(format: "Version %@", info.version),
					notes: info.notes,
					landscape: _verticalSizeClass == .compact
				) { feature in
					dismissCard { feature.destination?.open() }
				}
				.equatable()
				// Post-update only (owner 2027-01-02): green
				// clear-glass Continue + Later. No Install
				// options — nothing is being installed here.
				VStack(spacing: 10) {
					_PrimaryButton(title: "Continue", green: true) {
						dismissCard {}
					}
					_SecondaryButton(title: "Later") {
						dismissCard {}
					}
				}
				.fixedSize(horizontal: false, vertical: true)
				.padding(.horizontal, 20)
				.padding(.bottom, 14)
			}
		}
		.environment(\.layoutDirection, .leftToRight)
		.environment(\.locale, Locale(identifier: "en_US"))
		// Same bubble rule as the update card: the download
		// bubble stays hidden while this card is up.
		.onAppear { SelfUpdateManager.shared.setShown(true) }
		.onDisappear {
			SelfUpdateManager.shared.setShown(false)
			SelfUpdateManager.shared.markPostUpdateSeen()
		}
	}

	private func _close() {
		SelfUpdateManager.shared.markPostUpdateSeen()
		if let onClose { onClose() } else { dismiss() }
	}
}

// MARK: - Hidden update pill

/// Floating glass pill left behind when the update card is
/// hidden: live status while the update runs in the background,
/// one tap reopens the card exactly as it was. Lives in the
/// StatusPills bottom stack, which owns the bottom padding, so
/// it stacks with the other pills instead of covering them.
struct SelfUpdateHiddenPill: View {
	@ObservedObject private var _manager = SelfUpdateManager.shared

	private var _fraction: Double? {
		switch _manager.phase {
		case .downloading(let value): value
		case .installing where _manager.installProgress > 0: _manager.installProgress
		default: nil
		}
	}

	private var _isFailed: Bool {
		if case .failed = _manager.phase { true } else { false }
	}

	private func _label(_ release: SelfUpdateRelease) -> String {
		switch _manager.phase {
		case .idle:
			String(format: "Update to %@", release.version)
		case .downloading(let value):
			"\("Updating") \(Int((value * 100).rounded()))%"
		case .importing:
			"Prepare"
		case .signing:
			"Sign"
		case .installing:
			"Install"
		case .signedReady:
			"Update Ready"
		case .failed:
			"Update Failed"
		case .done:
			"Updating"
		}
	}

	var body: some View {
		if let release = _manager.hiddenRelease {
			Button { _manager.reopenCard() } label: {
				HStack(spacing: 9) {
					ZStack {
						if let fraction = _fraction {
							Circle()
								.stroke(Color.white.opacity(0.3), lineWidth: 2.5)
							Circle()
								.trim(from: 0, to: min(1, max(0, fraction)))
								.stroke(_watusiPill, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
								.rotationEffect(.degrees(-90))
								.animation(.easeInOut(duration: 0.3), value: fraction)
						}
						Image(systemName: _isFailed
							? "exclamationmark.triangle.fill"
							: _manager.phase == .signedReady
								? "checkmark.circle.fill"
								: "arrow.triangle.2.circlepath")
							.font(.wasm(.footnote).weight(.bold))
							.foregroundStyle(_isFailed ? .red : _watusiGreen)
					}
					.frame(width: 26, height: 26)
					Text(verbatim: _label(release))
						.font(.wasm(.subheadline).weight(.semibold))
						.lineLimit(1)
					Image(systemName: "chevron.up")
						.font(.wasm(.caption2).weight(.bold))
						.opacity(0.55)
				}
				.padding(.horizontal, 15)
				.padding(.vertical, 11)
				.wasmGlassButton(corner: 24, flat: true)
				.shadow(color: (_isFailed ? Color.red : _watusiGreen).opacity(0.22), radius: 8, y: 4)
			}
			.buttonStyle(PressableStyle(scale: 0.97))
			.accessibilityLabel("Show update card")
			.transition(.move(edge: .bottom).combined(with: .opacity))
		}
	}
}
