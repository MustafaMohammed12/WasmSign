//
//  TweaksView.swift
//  RyukSign
//
//  Created by Ryuk
//

import SwiftUI
import UIKit
import NimbleViews
import NimbleExtensions

// MARK: - Tab wrapper (Tweak Store + Saved library, v6.6)
struct TweaksView: View {
	@State private var _page = 0 // 0 = Store, 1 = Saved
	@ObservedObject private var _tabs = TabSelectionObserver.shared

	var body: some View {
		NBNavigationView(String.localized("Tweaks")) {
			VStack(spacing: 0) {
				Picker("", selection: $_page) {
					Text("Tweak Store").tag(0)
					Text("Saved").tag(1)
				}
				.pickerStyle(.segmented)
				.padding(.horizontal)
				.padding(.bottom, 8)

				if _page == 0 {
					TweakStoreView()
				} else {
					TweakLibraryList()
				}
			}
			.onAppear { _consumeSavedRequest() }
			.onChange(of: _tabs.tweaksSavedRequested) { _ in _consumeSavedRequest() }
		}
	}

	/// Shared .dylib/.deb imports land in Saved: show that page.
	private func _consumeSavedRequest() {
		guard _tabs.tweaksSavedRequested else { return }
		_page = 1
		_tabs.tweaksSavedRequested = false
	}
}

// MARK: - Reusable content (tab + Settings)
struct TweakLibraryList: View {
	@ObservedObject var manager = TweakManager.shared

	@State private var _isEditing = false
	@State private var _selection: Set<UUID> = []
	@State private var _query = ""
	@AppStorage("Feather.tweakSort") private var _sortRaw = ItemSortOption.dateNewest.rawValue

	// One sheet and one alert modifier, several on the same view shadow each other
	@State private var _sheet: Sheet?
	@State private var _alert: ActiveAlert?
	@State private var _folderNameField = ""
	@State private var _linkField = ""
	@State private var _isDownloadingFromLink = false
	@State private var _openFolder: UUID?
	@State private var _pullRefresh = HomePullRefreshModel()
	@Environment(\.horizontalSizeClass) private var _sizeClass

	// Setting state while a menu or alert dismisses drops the presentation.
	private func _show(_ sheet: Sheet) { Presentation.afterDismiss { _sheet = sheet } }
	private func _show(_ alert: ActiveAlert) { Presentation.afterDismiss { _alert = alert } }

	enum Sheet: Identifiable {
		case ipaExtract(URL)
		case extractLibrary
		case move(Set<UUID>)

		var id: String {
			switch self {
			case .ipaExtract: 		return "ipaExtract"
			case .extractLibrary: 	return "extractLibrary"
			case .move: 			return "move"
			}
		}
	}

	enum ActiveAlert: Identifiable {
		case newFolder
		case renameFolder(UUID)
		case confirmImport([URL])
		case downloadLink

		var id: String {
			switch self {
			case .newFolder: 			return "newFolder"
			case .renameFolder(let id): return "rename-\(id)"
			case .confirmImport: 		return "confirmImport"
			case .downloadLink: 		return "downloadLink"
			}
		}
	}

	private var _sort: ItemSortOption { ItemSortOption(rawValue: _sortRaw) ?? .dateNewest }

	private func _matches(_ tweak: ManagedTweak) -> Bool {
		let q = _query.trimmingCharacters(in: .whitespaces)
		guard !q.isEmpty else { return true }
		return tweak.name.localizedCaseInsensitiveContains(q)
			|| (tweak.notes ?? "").localizedCaseInsensitiveContains(q)
			|| tweak.autoInjectBundleIds.contains { $0.localizedCaseInsensitiveContains(q) }
	}

	private var _allFiltered: [ManagedTweak] {
		manager.tweaks.filter(_matches).sorted(by: _sort.comparator())
	}
	private var _autoTweaks: [ManagedTweak] { _allFiltered.filter { $0.hasAutoRule && $0.folderId == nil } }
	private var _uncategorized: [ManagedTweak] { _allFiltered.filter { !$0.hasAutoRule && $0.folderId == nil } }
	private var _folders: [TweakFolder] {
		manager.folders.sorted(by: _folderComparator)
	}
	private func _folderComparator(_ a: TweakFolder, _ b: TweakFolder) -> Bool {
		switch _sort {
		case .nameAZ: 		return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
		case .nameZA: 		return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedDescending
		case .dateNewest: 	return a.dateAdded > b.dateAdded
		case .dateOldest: 	return a.dateAdded < b.dateAdded
		case .sizeLargest: 	return manager.tweakCount(inFolder: a.id) > manager.tweakCount(inFolder: b.id)
		}
	}
	private var _hasGroups: Bool {
		(!_folders.isEmpty && !_isEditing) || !_autoTweaks.isEmpty
	}
	private var _isSearching: Bool { !_query.trimmingCharacters(in: .whitespaces).isEmpty }
	private var _visibleSelectableIds: Set<UUID> {
		_isSearching
			? Set(_allFiltered.map { $0.id })
			: Set((_autoTweaks + _uncategorized).map { $0.id })
	}

	private var _navTitle: String {
		_isEditing ? String.localized("%lld Selected", arguments: _selection.count) : String.localized("Tweaks")
	}

	var body: some View {
		Group {
			if manager.tweaks.isEmpty && manager.folders.isEmpty {
				_emptyState
			} else {
				TweakList {
					WasmPullMarker(model: _pullRefresh, space: "wasmSavedTweaksScroll")
					_listContent
				}
				.wasmPullRefresh(model: _pullRefresh, space: "wasmSavedTweaksScroll") { manager.reload() }
				.navigationTitle(_navTitle)
				.searchable(text: $_query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: Text(verbatim: .localized("Search tweaks")))
			}
		}
		.tabPage()
		.toolbar { _toolbar }
		.selectionActionBar(isActive: _isEditing, actions: _selectionActions)
		.navigationDestination(isPresented: Binding(get: { _openFolder != nil }, set: { if !$0 { _openFolder = nil } })) {
			_openFolder.map { TweakFolderView(folderId: $0) }
		}
		.sheet(item: $_sheet) { sheet in _sheetView(sheet) }
		.alert(
			_alertTitle,
			isPresented: Binding(get: { _alert != nil }, set: { if !$0 { _alert = nil } })
		) {
			_alertButtons
		} message: {
			_alertMessage
		}
		.animation(.smooth, value: manager.tweaks)
		.animation(.smooth, value: manager.folders)
		.animation(.smooth, value: _isEditing)
		.animation(.smooth, value: _selection)
	}

	// MARK: - Alert content

	private var _alertTitle: String {
		switch _alert {
		case .renameFolder: 	return .localized("Rename Folder")
		case .confirmImport: 	return .localized("Import Tweaks?")
		case .downloadLink: 	return .localized("Download from Link")
		case .newFolder, .none: return .localized("New Folder")
		}
	}

	@ViewBuilder
	private var _alertButtons: some View {
		switch _alert {
		case .newFolder, .renameFolder:
			TextField(String.localized("Folder Name"), text: $_folderNameField)
			Button(String.localized("Cancel"), role: .cancel) {}
			Button(String.localized("Save")) { _commitFolderAlert() }
		case .confirmImport(let urls):
			Button(String.localized("Cancel"), role: .cancel) {}
			Button(String.localized("Import %lld", arguments: urls.count)) { _importFiles(urls) }
		case .downloadLink:
			TextField(String.localized("URL"), text: $_linkField)
				.keyboardType(.URL)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()
			Button(String.localized("Cancel"), role: .cancel) { _linkField = "" }
			Button(String.localized("Download")) { _startLinkDownload() }
		case .none:
			EmptyView()
		}
	}

	@ViewBuilder
	private var _alertMessage: some View {
		switch _alert {
		case .confirmImport(let urls):
			Text(verbatim: .localized("Add %lld files to your Tweak Manager?", arguments: urls.count))
		case .downloadLink:
			Text(verbatim: .localized("Paste a direct .deb or .dylib link."))
		default:
			EmptyView()
		}
	}

	// MARK: - Sheets

	@ViewBuilder
	private func _sheetView(_ sheet: Sheet) -> some View {
		switch sheet {
		case .ipaExtract(let url):
			TweakIPAExtractView(ipaURL: url)
		case .extractLibrary:
			TweakAppExtractPickerView()
		case .move(let ids):
			TweakFolderPickerView(currentFolderId: nil) { target in
				manager.moveTweaks(ids, toFolder: target)
				if let folder = manager.folder(target) {
					Toast.success(String.localized("Moved %lld to %@", arguments: ids.count, folder.name), systemImage: "folder.fill")
				}
				_isEditing = false
				_selection.removeAll()
			}
		}
	}

	// MARK: - Import

	private func _pickImport() {
		DocumentPicker.open([.dylib, .deb], multiple: true, folder: .tweaks) { urls in
			if urls.count >= 10 {
				_show(.confirmImport(urls))
			} else {
				_importFiles(urls)
			}
		}
	}

	private func _pickIPA() {
		DocumentPicker.open([.ipa, .tipa], folder: .apps) { urls in
			guard let url = urls.first else { return }
			_show(.ipaExtract(url))
		}
	}

	private func _askDownloadLink() {
		// A copied link is almost always the one being added.
		if _linkField.isEmpty,
		   let copied = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
		   let url = URL(string: copied),
		   ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
		   url.host != nil {
			_linkField = copied
		}
		_show(.downloadLink)
	}

	private func _startLinkDownload() {
		guard !_isDownloadingFromLink else { return }
		let raw = _linkField.trimmingCharacters(in: .whitespacesAndNewlines)
		guard let url = URL(string: raw),
			  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
			  url.host != nil else {
			Toast.error(String.localized("Invalid URL"))
			return
		}
		_linkField = ""
		_isDownloadingFromLink = true
		Toast.info(String.localized("Downloading tweak…"), systemImage: "arrow.down.circle")
		Task { await _downloadTweak(from: url) }
	}

	@MainActor
	private func _downloadTweak(from url: URL) async {
		defer { _isDownloadingFromLink = false }
		do {
			var request = URLRequest(url: url)
			request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
			request.timeoutInterval = 180
			let (tmp, response) = try await URLSession.shared.download(for: request)
			guard let http = response as? HTTPURLResponse,
				  (200..<300).contains(http.statusCode) else {
				try? FileManager.default.removeItem(at: tmp)
				Toast.error(String.localized("Download failed"), duration: .sticky)
				return
			}

			// The real file name can come from the server
			// (Content-Disposition) or the final URL after
			// redirects; the pasted link is the last resort.
			let suggested = response.suggestedFilename
				?? response.url?.lastPathComponent
				?? url.lastPathComponent
			let cleanName = URL(fileURLWithPath: suggested.removingPercentEncoding ?? suggested)
				.lastPathComponent
				.replacingOccurrences(of: "/", with: "-")
			guard let fileName = _tweakFileName(cleanName, downloadedAt: tmp) else {
				try? FileManager.default.removeItem(at: tmp)
				Toast.error(
					String.localized("That link didn't return a .deb or .dylib file"),
					duration: .sticky
				)
				return
			}

			let destDir = FileManager.default.temporaryDirectory
				.appendingPathComponent(UUID().uuidString, isDirectory: true)
			let dest = destDir.appendingPathComponent(fileName)
			do {
				try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
				try FileManager.default.moveItem(at: tmp, to: dest)
			} catch {
				try? FileManager.default.removeItem(at: tmp)
				try? FileManager.default.removeItem(at: destDir)
				throw error
			}
			defer { try? FileManager.default.removeItem(at: destDir) }
			_importFiles([dest])
		} catch {
			Toast.error(error.localizedDescription, duration: .sticky)
		}
	}

	/// Trusts the extension only when the bytes agree, so an
	/// HTML sign-in/error page saved as ".deb" never lands in
	/// the library. A link with no usable extension is named
	/// from the file itself (.deb archive / Mach-O dylib).
	private func _tweakFileName(_ suggested: String, downloadedAt file: URL) -> String? {
		guard let handle = try? FileHandle(forReadingFrom: file),
			  let head = try? handle.read(upToCount: 8),
			  !head.isEmpty else { return nil }
		try? handle.close()

		let isDeb = head.starts(with: Array("!<arch>\n".utf8))
		let machO: [[UInt8]] = [
			[0xFE, 0xED, 0xFA, 0xCE], [0xCE, 0xFA, 0xED, 0xFE],
			[0xFE, 0xED, 0xFA, 0xCF], [0xCF, 0xFA, 0xED, 0xFE],
			[0xCA, 0xFE, 0xBA, 0xBE], [0xBE, 0xBA, 0xFE, 0xCA],
			[0xCA, 0xFE, 0xBA, 0xBF], [0xBF, 0xBA, 0xFE, 0xCA]
		]
		let isDylib = machO.contains { head.starts(with: $0) }
		guard isDeb || isDylib else { return nil }
		let realExt = isDeb ? "deb" : "dylib"

		let nameURL = URL(fileURLWithPath: suggested)
		let ext = nameURL.pathExtension.lowercased()
		if ext == realExt {
			let base = nameURL.deletingPathExtension().lastPathComponent
			return base.isEmpty ? "Tweak.\(realExt)" : suggested
		}
		// Wrong or missing extension: keep a readable base
		// name when there is one, name it by its real type.
		let base = (ext.isEmpty ? suggested : nameURL.deletingPathExtension().lastPathComponent)
			.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
		return "\(base.isEmpty ? "Tweak" : base).\(realExt)"
	}

	private func _importFiles(_ urls: [URL]) {
		guard !urls.isEmpty else { return }
		var addedIds: Set<UUID> = []
		for url in urls {
			if let tweak = manager.addTweak(name: url.deletingPathExtension().lastPathComponent, from: url) {
				addedIds.insert(tweak.id)
			}
		}
		if !addedIds.isEmpty {
			let message: String = addedIds.count == 1
				? String.localized("Imported %@", arguments: urls[0].lastPathComponent)
				: String.localized("Imported %lld tweaks", arguments: addedIds.count)
			Toast.success(message, systemImage: "wrench.and.screwdriver.fill")
			if !manager.folders.isEmpty {
				_show(.move(addedIds))
			}
		} else {
			Toast.error(String.localized("Couldn't import tweak"), duration: .sticky)
		}
	}

	// MARK: - Folder alert

	private func _commitFolderAlert() {
		switch _alert {
		case .newFolder: 			manager.addFolder(name: _folderNameField)
		case .renameFolder(let id): manager.renameFolder(id, to: _folderNameField)
		default: 					break
		}
	}

	// MARK: - Selection actions

	private var _selectionActions: [SelectionBarAction] {
		[
			SelectionBarAction(title: .localized("Move"), systemImage: "folder", enabled: !_selection.isEmpty) {
				_show(.move(_selection))
			},
			SelectionBarAction(title: .localized("Share"), systemImage: "square.and.arrow.up", enabled: !_selection.isEmpty) {
				_shareSelection()
			},
			SelectionBarAction(title: .localized("Save"), systemImage: "arrow.down.doc", enabled: !_selection.isEmpty) {
				_saveSelection()
			},
			SelectionBarAction(title: .localized("Delete"), systemImage: "trash", role: .destructive, enabled: !_selection.isEmpty) {
				_performDelete(_selection)
			}
		]
	}

	private func _shareSelection() {
		let urls = manager.exportableURLs(forTweakIds: _selection)
		guard !urls.isEmpty else { Toast.error(String.localized("Couldn't prepare the files"), duration: .long); return }
		UIActivityViewController.show(activityItems: urls)
	}

	private func _saveSelection() {
		let urls = manager.exportableURLs(forTweakIds: _selection)
		guard !urls.isEmpty else { Toast.error(String.localized("Couldn't prepare the files"), duration: .long); return }
		DocumentPicker.export(urls)
	}
}

// MARK: - Toolbar
extension TweakLibraryList {
	@ToolbarContentBuilder
	private var _toolbar: some ToolbarContent {
		if _isEditing {
			ToolbarItem(placement: .topBarLeading) {
				Button(_selection == _visibleSelectableIds ? String.localized("Deselect All") : String.localized("Select All")) {
					if _selection == _visibleSelectableIds {
						_selection.removeAll()
					} else {
						_selection = _visibleSelectableIds
					}
				}
			}
			// A .bottomBar item hides behind the tab bar
			ToolbarItem(placement: .topBarTrailing) {
				Button(String.localized("Done")) {
					_isEditing = false
					_selection.removeAll()
				}
				.fontWeight(.semibold)
			}
		} else {
			// Kept mounted, a toolbar item inserted during an animation misses taps
			ToolbarItem(placement: .topBarLeading) {
				Button(String.localized("Select")) { _isEditing = true }
					.disabled(manager.tweaks.isEmpty)
			}
			ToolbarItem(placement: .topBarTrailing) {
				Menu {
					Button(String.localized("Import File"), systemImage: "doc.badge.plus", action: _pickImport)
					Button(String.localized("Download from Link"), systemImage: "link", action: _askDownloadLink)
						.disabled(_isDownloadingFromLink)
					Button(String.localized("Extract from IPA"), systemImage: "shippingbox", action: _pickIPA)
					Button(String.localized("Extract from Library App"), systemImage: "square.grid.2x2") { _show(.extractLibrary) }
					Divider()
					Button(String.localized("New Folder"), systemImage: "folder.badge.plus") {
						_folderNameField = ""
						_show(.newFolder)
					}
				} label: {
					Image(systemName: "plus")
						.accessibilityLabel(String.localized("Add"))
				}
			}
			ToolbarItem(placement: .topBarTrailing) {
				Menu {
					Picker(String.localized("Sort By"), selection: $_sortRaw) {
						ForEach(ItemSortOption.allCases) { option in
							Label(option.label, systemImage: option.systemImage).tag(option.rawValue)
						}
					}
				} label: {
					Image(systemName: "line.3.horizontal.decrease")
						.accessibilityLabel(String.localized("Options"))
				}
				.disabled(manager.tweaks.isEmpty)
			}
		}
	}

	private func _performDelete(_ ids: Set<UUID>) {
		// Leaving edit mode before the batch delete avoids a list diff crash.
		Confirmation.delete(ids, isBulk: true) {
			_selection.removeAll()
			_isEditing = false
		}
	}

	private func _exportable(_ tweak: ManagedTweak) -> URL? {
		guard let version = tweak.activeVersion else {
			Toast.error(String.localized("This tweak has no versions"), duration: .long)
			return nil
		}
		guard let url = manager.exportableURL(for: tweak, version: version) else {
			Toast.error(String.localized("Couldn't prepare the file"), duration: .long)
			return nil
		}
		return url
	}

	private func _share(_ tweak: ManagedTweak) {
		guard let url = _exportable(tweak) else { return }
		UIActivityViewController.show(activityItems: [url])
	}

	private func _exportToFiles(_ tweak: ManagedTweak) {
		guard let url = _exportable(tweak) else { return }
		DocumentPicker.export([url])
	}

	// MARK: - Folder export

	private func _folderExportURL(_ folderId: UUID) -> URL? {
		guard let url = manager.exportFolder(folderId) else {
			Toast.error(String.localized("This folder is empty"), duration: .long)
			return nil
		}
		return url
	}

	private func _shareFolder(_ folderId: UUID) {
		guard let url = _folderExportURL(folderId) else { return }
		UIActivityViewController.show(activityItems: [url])
	}

	private func _saveFolder(_ folderId: UUID) {
		guard let url = _folderExportURL(folderId) else { return }
		DocumentPicker.export([url])
	}
}

// MARK: - Rows / empty
extension TweakLibraryList {
	@ViewBuilder
	private var _emptyState: some View {
		NBContentUnavailable(
			String.localized("No Tweaks"),
			systemImage: TabEnum.tweaks.icon,
			description: .localized("Import a .dylib or .deb, or send one over from Web Manager in Settings.")
		) {
			Button {
				_pickImport()
			} label: {
				Label(String.localized("Import Tweak"), systemImage: "plus")
			}
		}
	}

	@ViewBuilder
	private func _row(for tweak: ManagedTweak) -> some View {
		if _isEditing {
			Button {
				if _selection.contains(tweak.id) { _selection.remove(tweak.id) }
				else { _selection.insert(tweak.id) }
			} label: {
				HStack(spacing: 12) {
					Image(systemName: _selection.contains(tweak.id) ? "checkmark.circle.fill" : "circle")
						.foregroundStyle(_selection.contains(tweak.id) ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
					TweakRowLabel(tweak: tweak)
				}
			}
		} else {
			TweakLibraryRow(
				tweak: tweak,
				onShare: { _share(tweak) },
				onExport: { _exportToFiles(tweak) },
				onMove: { _show(.move([tweak.id])) },
				onDelete: { Confirmation.delete([tweak.id]) }
			)
		}
	}

	// MARK: List content

	@ViewBuilder
	var _listContent: some View {
		if _isSearching {
			NBSection(String.localized("Results"), secondary: "\(_allFiltered.count)") {
				ForEach(_allFiltered) { _row(for: $0) }
				if _allFiltered.isEmpty {
					Text(verbatim: .localized("No matches."))
						.font(.wasm(.footnote))
						.foregroundColor(.disabled())
				}
			}
		} else {
			if !_folders.isEmpty && !_isEditing {
				Section {
					if _sizeClass == .compact {
						CollectionTileGrid { _folderTiles }
							.listRowInsets(EdgeInsets())
							.listRowBackground(Color.clear)
					} else {
						_folderTiles
					}
				}
			}

			if !_autoTweaks.isEmpty {
				NBSection(String.localized("Auto-Inject"), secondary: "\(_autoTweaks.count)") {
					ForEach(_autoTweaks) { _row(for: $0) }
				} footer: {
					Text(verbatim: .localized("These inject automatically when you sign matching apps."))
						.frame(maxWidth: .infinity, alignment: .leading)
				}
			}

			if _hasGroups {
				if !_uncategorized.isEmpty {
					NBSection(String.localized("Other"), secondary: "\(_uncategorized.count)") {
						ForEach(_uncategorized) { _row(for: $0) }
					}
				}
			} else {
				NBSection(String.localized("Library"), secondary: "\(_uncategorized.count)") {
					ForEach(_uncategorized) { _row(for: $0) }
				} footer: {
					Text(verbatim: .localized("Tap a tweak to choose when and where it injects."))
						.frame(maxWidth: .infinity, alignment: .leading)
				}
			}
		}
	}

	private var _folderTiles: some View {
		ForEach(_folders) { folder in
			Button {
				_openFolder = folder.id
			} label: {
				CollectionTile(
					title: folder.name,
					caption: .localized("%lld items", arguments: manager.tweakCount(inFolder: folder.id)),
					fill: Color(.secondarySystemGroupedBackground)
				) {
					Image(systemName: "folder.fill")
						.font(.wasm(.title))
						.foregroundStyle(.tint)
				}
			}
			.buttonStyle(.plain)
			.contextMenu { _folderMenu(folder) }
		}
	}

	@ViewBuilder
	private func _folderMenu(_ folder: TweakFolder) -> some View {
		Button(String.localized("Share Folder"), systemImage: "square.and.arrow.up") { _shareFolder(folder.id) }
		Button(String.localized("Save Folder to Files"), systemImage: "arrow.down.doc") { _saveFolder(folder.id) }
		Button(String.localized("Rename"), systemImage: "pencil") {
			_folderNameField = folder.name
			_show(.renameFolder(folder.id))
		}
		Divider()
		Button(String.localized("Delete Folder"), systemImage: "trash", role: .destructive) { Confirmation.delete(folder) }
	}
}
