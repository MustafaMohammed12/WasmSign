//
//  SourcesViewModel.swift
//  RyukSign
//
//  Created by samara on 30.04.2025.
//

import Foundation
import AltSourceKit
import SwiftUI
import NimbleJSON
import OSLog

// MARK: - Class
final class SourcesViewModel: ObservableObject {
	static let shared = SourcesViewModel()

	typealias RepositoryDataHandler = Result<ASRepository, Error>

	private let _dataService = NBFetchService()

	/// `true` when no load is in progress (idle).
	@Published var isFinished = true
	/// Bumped when a launch load fully finishes (cache preload
	/// + stale refresh, failures included). Home keys one
	/// rebuild on it so a snapshot-held Home can accept the
	/// final live sections even when a source failed and the
	/// rebuild covers fewer catalogs than the snapshot.
	@Published private(set) var completedLoads = 0
	@Published var sources: [AltSource: ASRepository] = [:] {
		didSet { revision &+= 1 }
	}
	/// Bumped on every catalog publish. Home keys its section
	/// rebuild on this instead of sorting + hashing the whole
	/// sources dictionary on every render.
	private(set) var revision = 0

	/// The single in-flight load. All loads are serialized through this.
	private var currentFetchTask: Task<Void, Never>?
	/// Source URLs of the last completed load; skips re-fetching an identical set.
	private var lastLoadedKey: Set<String>?
	/// When the last load finished: duplicate triggers
	/// (init + onAppear + scenePhase, tab appears) inside a
	/// short window skip instead of re-running the whole
	/// pass; after it, the stale filter decides per source.
	private var lastLoadFinishedAt: Date?
	/// Whether the last launch load actually refreshed, so a
	/// refresh=true caller joining after a cache-only load
	/// is not window-skipped out of its refresh.
	private var _lastLaunchRefreshed = false
	private var backgroundTaskManager: BackgroundTaskManager?
	private var _launchTask: Task<Void, Never>?
	private var _launchKey: Set<String>?
	private var _launchRefresh = false
	private var _preloadTask: Task<Void, Never>?
	private var _preloadKey: Set<String>?
	/// Nested loads (launch -> fetch) share one
	/// isFinished/completedLoads edge: the inner fetch
	/// finishing used to publish "finished" (and bump
	/// completedLoads) while the launch load was still
	/// running, then the outer load bumped it again.
	private var _activeLoads = 0

	@MainActor
	private func _beginLoad() {
		_activeLoads += 1
		isFinished = false
	}

	@MainActor
	private func _endLoad() {
		_activeLoads = max(0, _activeLoads - 1)
		if _activeLoads == 0 {
			isFinished = true
			completedLoads &+= 1
		}
	}

	private func key(for sources: [AltSource]) -> Set<String> {
		Set(sources.compactMap { $0.sourceURL?.absoluteString })
	}

	/// Every requested source present with at least one app.
	/// Matched by URL, not object identity: Storage and
	/// FetchRequest hand out different AltSource instances.
	@MainActor
	private func _isComplete(_ sourcesArray: [AltSource]) -> Bool {
		let loaded = Set(sources.compactMap { pair -> String? in
			// Arcade Games may legitimately hold zero games
			// until sources load; present counts as loaded.
			guard !pair.value.apps.isEmpty
				|| pair.key.sourceURL.map(BuiltInSources.isGames) == true
			else { return nil }
			return pair.key.sourceURL?.absoluteString
		})
		return key(for: sourcesArray).isSubset(of: loaded)
	}

	@MainActor
	func sourceID(for repository: ASRepository) -> String? {
		// Lists with hidden or favorite apps pass on filtered copies
		sources.first { $0.value.id == repository.id && $0.value.name == repository.name }?.key.identifier
	}

	/// Launch load, in order: publish every cached catalog first
	/// (Home paints complete, no manual refresh), then refresh
	/// stale/missing sources from the network behind it. Safe to
	/// call from app init, onAppear and scene activation — loads
	/// coalesce, and an incomplete load never counts as done.
	@MainActor
	func loadOnLaunch(_ sourcesArray: [AltSource], refresh: Bool = true) async {
		guard !sourcesArray.isEmpty else { return }
		if let running = _launchTask {
			// Coalesce only an identical (or weaker) request:
			// a different source set, or refresh=true joining
			// a cache-only load, must not be silently dropped.
			let covered = _launchKey == key(for: sourcesArray)
				&& (_launchRefresh || !refresh)
			await running.value
			if covered { return }
			await loadOnLaunch(sourcesArray, refresh: refresh)
			return
		}
		_launchKey = key(for: sourcesArray)
		_launchRefresh = refresh
		let task = Task { @MainActor in
			defer {
				self._launchTask = nil
				self._launchKey = nil
				self._launchRefresh = false
			}
			await self._loadOnLaunch(sourcesArray, refresh: refresh)
		}
		_launchTask = task
		await task.value
	}
	@MainActor
	private func _loadOnLaunch(_ sourcesArray: [AltSource], refresh: Bool) async {
		// Already complete + just loaded: return WITHOUT
		// flipping isFinished/completedLoads. Those publishes
		// bump Home's catalog revision and rebuild all of
		// Home, so every quick resume paid a full rebuild
		// even when fetchSources itself skipped the fetch.
		let window: TimeInterval = SourceCache.refresh == .always ? 15 : 90
		if key(for: sourcesArray) == lastLoadedKey,
		   _isComplete(sourcesArray),
		   !refresh || _lastLaunchRefreshed,
		   let finished = lastLoadFinishedAt,
		   Date().timeIntervalSince(finished) < window {
			return
		}
		// Loading from the first moment, not only when the
		// network pass starts: during cache preload isFinished
		// still read true, so Home treated a partial preload
		// rebuild as final and replaced its preserved
		// sections with a shrunken partial set.
		_beginLoad()
		defer { _endLoad() }
		await preloadCachedSources(sourcesArray)
		_lastLaunchRefreshed = refresh
		if refresh {
			await refreshStale(sourcesArray)
			// Warm jailbreak sources behind the app-source
			// refresh (stale-only, bounded, utility): the
			// Tweak Store then opens from the unified cache.
			TweakStoreService.warmConfiguredSources()
		} else {
			// Cache-only launch still fills sources that have no
			// usable cached catalog at all.
			await fetchSources(sourcesArray)
		}
	}

	/// Instant Home: publish the on-disk cached catalogs right
	/// away (parallel decode, no network) so Home paints on the
	/// first frame; the normal stale-refresh then updates behind
	/// it. Merges only missing sources, so calling it again
	/// after a partial load fills the gaps instead of no-oping.
	@MainActor
	func preloadCachedSources(_ sourcesArray: [AltSource]) async {
		if let running = _preloadTask {
			let covered = _preloadKey == key(for: sourcesArray)
			await running.value
			if covered { return }
			await preloadCachedSources(sourcesArray)
			return
		}
		_preloadKey = key(for: sourcesArray)
		let task = Task { @MainActor in
			defer {
				self._preloadTask = nil
				self._preloadKey = nil
			}
			await self._preloadCachedSources(sourcesArray)
		}
		_preloadTask = task
		await task.value
	}
	@MainActor
	private func _preloadCachedSources(_ sourcesArray: [AltSource]) async {
		// Cache-first, always: sources paint from their last
		// catalog directly, no setting can turn that off.
		// Skip sources already published: re-decoding their
		// catalogs on every call was pure launch latency.
		let loadedURLs = Set(sources.compactMap { pair -> String? in
			guard !pair.value.apps.isEmpty
				|| pair.key.sourceURL.map(BuiltInSources.isGames) == true
			else { return nil }
			return pair.key.sourceURL?.absoluteString
		})
		let items: [(AltSource, URL)] = sourcesArray.compactMap { source in
			guard let url = source.sourceURL,
				  !loadedURLs.contains(url.absoluteString)
			else { return nil }
			return (source, RyukSignAPI.catalogURL(for: url))
		}
		guard !items.isEmpty else { return }
		// Sliding window, not fixed chunks: a chunk barrier made
		// every batch wait for its slowest (largest) catalog
		// before the next batch even started decoding. Here a
		// finished decode immediately frees its slot, and each
		// catalog publishes the moment it lands. Four at a time
		// bounds memory on iPhone 12. Only missing keys merge,
		// so a network refresh landing meanwhile is never
		// overwritten by the cache. Indices cross task
		// boundaries, never the NSManagedObject itself.
		// First paint decodes wide/fast; a later preload
		// behind already-painted Home is background work:
		// narrower + utility so it never fights scrolling.
		let background = !sources.isEmpty
		let width = background ? 6 : 12
		// Publish in small batches, not per catalog: every
		// assignment re-renders every observer (Home, Sources,
		// Search) and re-triggers Home's section rebuild, so
		// 20 sources landing one by one meant 20 rebuilds of
		// the whole catalog during launch. First catalog still
		// publishes immediately; the rest coalesce at ~7/sec.
		var pending: [AltSource: ASRepository] = [:]
		var lastPublish = Date.distantPast
		func flushPending(force: Bool = false) {
			guard !pending.isEmpty else { return }
			let now = Date()
			guard force || now.timeIntervalSince(lastPublish) > (background ? 0.35 : 0.08) else { return }
			// One assignment for the batch: per-source assignment
			// published (and bumped revision) once per catalog,
			// defeating the batching above.
			var merged = sources
			for (source, repo) in pending where merged[source] == nil {
				merged[source] = repo
			}
			if merged.count != sources.count { sources = merged }
			pending.removeAll()
			lastPublish = now
		}
		await withTaskGroup(of: (Int, ASRepository)?.self) { group in
			var next = 0
			while next < min(width, items.count) {
				let index = next
				next += 1
				let url = items[index].1
				group.addTask(priority: background ? .utility : .userInitiated) {
					Self._decodeCached(url).map { (index, $0.repo) }
				}
			}
			for await hit in group {
				if next < items.count {
					let index = next
					next += 1
					let url = items[index].1
					group.addTask(priority: background ? .utility : .userInitiated) {
						Self._decodeCached(url).map { (index, $0.repo) }
					}
				}
				guard let hit, sources[items[hit.0].0] == nil else { continue }
				pending[items[hit.0].0] = hit.1
				flushPending()
			}
		}
		flushPending(force: true)
	}

	@MainActor
	func reload(_ changed: [AltSource]) async {
		// Never wipe the changed sources' catalogs: the old
		// copy stays published (and on disk) until the fresh
		// one lands, so the source never opens empty/slow —
		// and survives a failed refresh untouched.
		let forced = Set(changed.compactMap { source in
			source.sourceURL.map { RyukSignAPI.catalogURL(for: $0).absoluteString }
		})
		await fetchSources(Storage.shared.getSources(), forceURLs: forced)
	}

	@MainActor
	func refreshStale(_ sources: [AltSource]) async {
		// No key invalidation: that made every foreground
		// re-run a full second pass right after the load it
		// had just waited for. fetchSources' window + the
		// per-source stale filter decide what really fetches.
		await fetchSources(sources)
	}

	/// Loads every source's repository. Concurrent calls are serialized and coalesced.
	@MainActor
	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		await fetchSources(Array(sources), refresh: refresh, batchSize: batchSize)
	}

	@MainActor
	func fetchSources(_ sourcesArray: [AltSource], refresh: Bool = false, batchSize: Int = 4, forceURLs: Set<String> = []) async {
		let newKey = key(for: sourcesArray)

		// Coalesce: wait out any in-flight load. The task self-clears in its own
		// defer so awaiters exit instead of busy-spinning the main actor (0x8BADF00D).
		while let running = currentFetchTask {
			await running.value
		}

		// Same source set already loaded — skip (pull-to-refresh
		// bypasses this), but only when the load actually landed:
		// a launch that raced Core Data / a failed fetch used to
		// mark the set loaded while Home stayed empty until the
		// user pulled to refresh.
		let window: TimeInterval = SourceCache.refresh == .always ? 15 : 90
		if !refresh, forceURLs.isEmpty, newKey == lastLoadedKey,
		   _isComplete(sourcesArray),
		   let finished = lastLoadFinishedAt,
		   Date().timeIntervalSince(finished) < window {
			return
		}

		let task = Task {
			defer { self.currentFetchTask = nil }
			await self._performFetch(sourcesArray, key: newKey, force: refresh, batchSize: batchSize, forceURLs: forceURLs)
		}
		currentFetchTask = task
		await task.value
	}

	@MainActor
	private func _performFetch(_ sourcesArray: [AltSource], key: Set<String>, force: Bool, batchSize: Int, forceURLs: Set<String> = []) async {
		_beginLoad()
		// Low-priority "background refresh" is only for a refresh
		// running behind the FOREGROUND Home (never fight the
		// scroll). In a real background wake (BGAppRefresh /
		// keep-alive check) there is no scroll to protect and
		// iOS gives ~30s: utility QoS + .background network
		// service + low task priority there starved the fetch,
		// the wake expired before the diff, and background
		// notifications silently stopped. Real background =
		// normal priority and width.
		let appBackgrounded = UIApplication.shared.applicationState == .background

		if backgroundTaskManager == nil, UIApplication.shared.applicationState != .background {
			backgroundTaskManager = BackgroundTaskManager(
				taskName: "SourcesViewModel",
				expirationTitle: .localized("Loading repositories"),
				expirationBody: .localized("Repository loading will continue when you reopen the app")
			)
			backgroundTaskManager?.start()
		}

		defer {
			lastLoadedKey = key
			lastLoadFinishedAt = Date()
			_endLoad()
			backgroundTaskManager?.stop()
			backgroundTaskManager = nil
		}

		// Read CoreData (AltSource) fields on the main actor — it's not thread-safe.
		struct FetchItem {
			let source: AltSource
			let url: URL
			let headers: [String: String]
			let isPremium: Bool
			var cachedAt: Date?
		}

		// Arcade Games is synthesized from the other
		// catalogs after they load — never fetched.
		let gamesSources = sourcesArray.filter {
			$0.sourceURL.map(BuiltInSources.isGames) == true
		}
		var items: [FetchItem] = sourcesArray.compactMap { source in
			guard let url = source.sourceURL,
				  !BuiltInSources.isGames(url) else {
				if source.sourceURL == nil {
					Logger.misc.error("Source has no URL: \(source.name ?? "Unknown", privacy: .public)")
				}
				return nil
			}
			return FetchItem(
				source: source,
				url: RyukSignAPI.catalogURL(for: url),
				headers: RyukSignAPI.authHeaders(for: url).merging(UserAgentSettings.headers(forSource: source.identifier)) { $1 },
				isPremium: RyukSignAPI.isPremiumSource(url)
			)
		}

		Logger.misc.info("fetchSources START: \(items.count, privacy: .public) sources")

		let service = _dataService
		// Publish into a working copy cumulatively so `sources` is never blanked mid-load.
		var working: [AltSource: ASRepository] = [:]
		// Batched publishing (see preloadCachedSources): a
		// publish per landed catalog re-rendered every observer
		// and restarted Home's full-catalog rebuild each time.
		// And a refresh that changed nothing must not publish
		// at all — foregrounding the app used to rebuild Home
		// from scratch even when every catalog was still fresh.
		var needsPublish = false
		// Any catalog actually landing/changing in this pass.
		// Arcade Games is a pure function of these catalogs:
		// rebuilding it (classifying every app in every
		// source) on a pass where nothing changed was pure
		// CPU competing with Home/hero on every resume.
		var catalogChanged = false
		var lastPublish = Date.distantPast
		func publishIfNeeded(force: Bool = false) {
			guard needsPublish else { return }
			let now = Date()
			// Behind painted Home, publishes coalesce at
			// ~3/sec max (each one re-renders observers);
			// first paint (nothing published yet) is fast.
			let interval: TimeInterval = sources.isEmpty ? 0.08 : 0.35
			guard force || now.timeIntervalSince(lastPublish) > interval else { return }
			sources = working
			needsPublish = false
			lastPublish = now
		}

		// Direct cache link: current catalogs are protected
		// from pruning and always read/stored, every load.
		SourceCache.protect(items.map(\.url) + [BuiltInSources.gamesSourceURL])

		// Seed by URL: the already-loaded copy may be keyed by a
		// different AltSource instance (Storage vs FetchRequest),
		// and seeding by identity silently dropped it — Home then
		// lost that source until a manual refresh.
		let loadedByURL: [String: ASRepository] = Dictionary(
			sources.compactMap { pair in
				pair.key.sourceURL.map { ($0.absoluteString, pair.value) }
			},
			uniquingKeysWith: { first, _ in first }
		)
		for item in items {
			working[item.source] = loadedByURL[item.source.sourceURL?.absoluteString ?? ""]
		}
		// Keep the previous aggregate published while the
		// other catalogs refresh; it is rebuilt below.
		for source in gamesSources {
			working[source] = loadedByURL[BuiltInSources.gamesSourceURL.absoluteString]
		}

		do {
			// Sources preloadCachedSources already decoded only
			// need their cache date for the staleness decision —
			// stat, no second multi-megabyte decode of the same
			// catalog in the same launch (that double decode was
			// the single biggest launch cost). The rest decode
			// through a sliding window and publish as they land.
			var toDecode: [Int] = []
			for index in items.indices {
				if working[items[index].source]?.apps.isEmpty == false {
					items[index].cachedAt = SourceCache.date(for: items[index].url)
				} else {
					toDecode.append(index)
				}
			}
			let backgroundDecode = !sources.isEmpty && !appBackgrounded
			let width = backgroundDecode ? 6 : 12
			await withTaskGroup(of: (index: Int, date: Date, repo: ASRepository)?.self) { group in
				var cursor = 0
				while cursor < min(width, toDecode.count) {
					let index = toDecode[cursor]
					cursor += 1
					let url = items[index].url
					group.addTask(priority: backgroundDecode ? .utility : .userInitiated) {
						Self._decodeCached(url).map { (index, $0.date, $0.repo) }
					}
				}
				for await hit in group {
					if cursor < toDecode.count {
						let index = toDecode[cursor]
						cursor += 1
						let url = items[index].url
						group.addTask(priority: backgroundDecode ? .utility : .userInitiated) {
							Self._decodeCached(url).map { (index, $0.date, $0.repo) }
						}
					}
					guard let hit else { continue }
					let source = items[hit.index].source
					items[hit.index].cachedAt = hit.date
					if working[source] == nil {
						working[source] = hit.repo
						needsPublish = true
						catalogChanged = true
						publishIfNeeded()
					}
				}
			}
		}
		// A removed source must also leave Home: seeding dropped
		// it from `working`, so a key-count change is a publish
		// even when no catalog landed.
		if working.count != sources.count { needsPublish = true; catalogChanged = true }
		publishIfNeeded(force: true)

		// Arcade Games early paint: the aggregate used to
		// rebuild only after EVERY source's network fetch
		// finished, so a hero fed by the games source sat
		// empty/stale behind the slowest catalog even
		// though the cached catalogs already held the
		// games. When no usable aggregate is published
		// yet, build it now from the cached catalogs and
		// publish before the network pass; the final
		// rebuild below still replaces it with the fresh
		// one. Skipped when a cached aggregate already
		// paints, so a normal launch pays nothing extra.
		var gamesBuiltFromCurrentCatalogs = false
		if !gamesSources.isEmpty,
		   gamesSources.allSatisfy({ working[$0]?.apps.isEmpty != false }),
		   working.values.contains(where: { !$0.apps.isEmpty }) {
			let repositories = Array(working.values)
			let catalog = await Task.detached(priority: .utility) {
				BuiltInSources.gamesCatalog(from: repositories)
			}.value
			if !catalog.apps.isEmpty {
				for source in gamesSources { working[source] = catalog }
				sources = working
				gamesBuiltFromCurrentCatalogs = true
			}
		}

		do {
			items = items.filter { item in
				// Missing or empty catalogs always fetch, even
				// inside the freshness window / manual mode:
				// "fresh but empty" is exactly the state that
				// left Home blank until pull-to-refresh.
				let loaded = working[item.source]
				return force
					|| forceURLs.contains(item.url.absoluteString)
					|| loaded == nil
					|| loaded?.apps.isEmpty == true
					|| (item.cachedAt.map(SourceCache.isStale) ?? true)
			}
		}

		// Sliding window over the network too (was fixed batches
		// of 4): one slow source no longer stalls the next batch,
		// each catalog publishes the moment it lands, and six
		// in flight keeps the radio busy without flooding it.
		// Duplicate URLs (same source added twice) fetch once
		// and fan out to every copy.
		var uniqueIndices: [Int] = []
		var sourcesByURL: [String: [AltSource]] = [:]
		for (index, item) in items.enumerated() {
			let key = item.url.absoluteString
			if sourcesByURL[key] == nil { uniqueIndices.append(index) }
			sourcesByURL[key, default: []].append(item.source)
		}
		// All catalogs already usable = pure background
		// refresh: 6 in flight at utility (below), never
		// flooding radio/CPU under Home. Any missing/empty
		// catalog keeps the wide fast path.
		let allUsable = items.allSatisfy { working[$0.source]?.apps.isEmpty == false }
		let lowPriorityRefresh = allUsable && !appBackgrounded
		let width = lowPriorityRefresh ? 6 : max(batchSize, 12)
		await withTaskGroup(of: (Int, ASRepository?).self) { group in
			var cursor = 0
			while cursor < min(width, uniqueIndices.count) {
				let index = uniqueIndices[cursor]
				cursor += 1
				let item = items[index]
				let url = item.url
				let headers = item.headers
				let isPremium = item.isPremium
				let hasUsableCache = working[item.source]?.apps.isEmpty == false
				let forceProbe = force || forceURLs.contains(url.absoluteString)
				group.addTask(priority: lowPriorityRefresh ? .utility : .userInitiated) {
					(index, await Self._fetchCatalog(
						service: service, url: url, headers: headers,
						isPremium: isPremium,
						cacheURL: url,
						hasUsableCache: hasUsableCache,
						forceProbe: forceProbe,
						appBackgrounded: appBackgrounded
					))
				}
			}
			for await (idx, repo) in group {
				if cursor < uniqueIndices.count {
					let index = uniqueIndices[cursor]
					cursor += 1
					let item = items[index]
					let url = item.url
					let headers = item.headers
					let isPremium = item.isPremium
					let hasUsableCache = working[item.source]?.apps.isEmpty == false
					let forceProbe = force || forceURLs.contains(url.absoluteString)
					group.addTask(priority: lowPriorityRefresh ? .utility : .userInitiated) {
						(index, await Self._fetchCatalog(
							service: service, url: url, headers: headers,
							isPremium: isPremium,
							cacheURL: url,
							hasUsableCache: hasUsableCache,
							forceProbe: forceProbe,
							appBackgrounded: appBackgrounded
						))
					}
				}
				guard let repo else { continue }
				for source in sourcesByURL[items[idx].url.absoluteString] ?? [] {
					working[source] = repo
				}
				needsPublish = true
				catalogChanged = true
				gamesBuiltFromCurrentCatalogs = false
				publishIfNeeded()
			}
		}
		publishIfNeeded(force: true)

		// Arcade Games: rebuild the games-only aggregate
		// from the catalogs that just loaded (in-memory,
		// off the network path) and publish it with them.
		let previousGames = gamesSources.first.flatMap { working[$0] }
		if !gamesSources.isEmpty,
		   (catalogChanged && !gamesBuiltFromCurrentCatalogs) || force || previousGames == nil {
			let repositories = Array(working.values)
			let catalog = await Task.detached(priority: .utility) {
				BuiltInSources.gamesCatalog(from: repositories)
			}.value
			// Publish only on a real change: assigning
			// `sources` unconditionally re-rendered Home
			// and restarted its full rebuild on every
			// fetch/resume, even when nothing changed.
			let previous = previousGames
			let changed = previous == nil
				|| previous!.apps.count != catalog.apps.count
				|| zip(previous!.apps, catalog.apps).contains {
					$0.currentUniqueId != $1.currentUniqueId
						|| $0.currentVersion != $1.currentVersion
						// Same game, new download URL/icon in
						// its home source: publish, or Arcade
						// GET keeps fetching the dead URL.
						|| $0.currentDownloadUrl != $1.currentDownloadUrl
						|| $0.iconURL != $1.iconURL
				}
			if changed {
				for source in gamesSources { working[source] = catalog }
				sources = working
			}
		}

		Logger.misc.info("fetchSources DONE: \(working.count, privacy: .public)/\(items.count, privacy: .public) loaded")
	}

	// MARK: - Workers (nonisolated, Sendable inputs only)

	private static func _decodeCached(_ url: URL) -> (date: Date, repo: ASRepository)? {
		guard let hit = SourceCache.data(for: url) else { return nil }
		// Arcade Games cache never paints as stored: it is
		// re-filtered through the current strict classifier
		// with its original evidence, and a cache written by
		// an older classifier (which may hold apps/emulators
		// filed under forced "games") is refused outright
		// until the aggregate rebuilds from live catalogs.
		if BuiltInSources.isGames(url) {
			guard let repo = BuiltInSources.sanitizedCachedGamesCatalog(hit.data)
			else { return nil }
			return (hit.date, repo)
		}
		guard let repo = try? JSONDecoder().decode(ASRepository.self, from: hit.data)
		else { return nil }
		return (hit.date, repo)
	}

	private static func _fetchCatalog(
		service: NBFetchService,
		url: URL,
		headers: [String: String],
		isPremium: Bool,
		cacheURL: URL?,
		hasUsableCache: Bool,
		forceProbe: Bool = false,
		appBackgrounded: Bool = false
	) async -> ASRepository? {
		// Built-in TryBox source: no catalog JSON exists to
		// fetch, the catalog is synthesized and its updates
		// are probed from the official release URLs.
		if BuiltInSources.isGames(url) {
			// Synthesized in _performFetch from loaded
			// catalogs; nothing to fetch here.
			return nil
		}
		if BuiltInSources.isTryBox(url) {
			return await BuiltInSources.tryBoxCatalog(forceProbe: forceProbe)
		}
		// GitHub repo sources are built from the Releases API,
		// not fetched as AltStore JSON from the repo web page.
		if let ref = GitHubSource.parse(url) {
			do {
				let fetched = try await GitHubSource.fetchWithData(ref, token: GitHubTokenStore.token)
				// Cache like every other source: without this,
				// each launch/refresh burned GitHub API quota
				// (60/hour unauthenticated) until GitHub
				// sources silently loaded empty. The cache
				// also serves as the fallback when a later
				// fetch fails or is rate-limited.
				if let cacheURL {
					// Persist behind the publish: hashing +
					// writing megabytes must not delay the
					// catalog appearing on screen.
					let data = fetched.data
					Task.detached(priority: .utility) {
						SourceCache.store(data, for: cacheURL)
					}
				}
				return fetched.repository
			} catch {
				Logger.misc.error("GitHub source fetch FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
				return nil
			}
		}
		// Conditional revalidation: an unchanged catalog answers
		// 304 and the cached copy (already published) stays,
		// instead of re-downloading megabytes every refresh.
		// Validators only when a usable cached copy is already
		// published: a 304 against a corrupt / empty cache
		// would keep the source empty.
		let validators = hasUsableCache ? cacheURL.flatMap { SourceCache.validators(for: $0) } : nil
		return await withCheckedContinuation { continuation in
			service.fetch(
				from: url,
				headers: headers,
				etag: validators?.etag,
				lastModified: validators?.lastModified,
				onResponseData: { data, etag, lastModified in
					if let cacheURL {
						Task.detached(priority: .utility) {
							SourceCache.store(data, for: cacheURL, etag: etag, lastModified: lastModified)
						}
					}
				},
				onNotModified: { etag, lastModified in
					if let cacheURL {
						Task.detached(priority: .utility) {
							SourceCache.touch(for: cacheURL, etag: etag, lastModified: lastModified)
						}
					}
				},
				background: hasUsableCache && !forceProbe && !appBackgrounded
			) { (result: RepositoryDataHandler) in
				switch result {
				case .success(let repo):
					continuation.resume(returning: repo)
				case .failure(let error):
					if let fetchError = error as? NBFetchService.NBFetchServiceError,
					   case .notModified = fetchError {
						// Cached copy is current; keep it.
					} else {
						Logger.misc.error("Source fetch FAILED\(isPremium ? " [PREMIUM]" : "", privacy: .public) \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
					}
					continuation.resume(returning: nil)
				}
			}
		}
	}
}
