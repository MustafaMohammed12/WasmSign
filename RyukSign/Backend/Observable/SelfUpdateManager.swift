//
//  SelfUpdateManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import CryptoKit
import Combine
import CoreData
import UIKit
import IDeviceSwift
import NimbleExtensions
import OSLog
import UserNotifications

enum SelfUpdateMethod: Int {
	case server = 0
	case idevice = 1
}

struct SelfUpdateRelease: Identifiable, Equatable {
	let id: Int
	let tag: String
	let version: String
	let title: String
	let notes: String
	let publishedAt: Date?
	let downloadURL: URL?
	let releaseURL: URL?
	let isPrerelease: Bool
	let assetSize: Int64
	let assetDigest: String?
	let isSemver: Bool

	enum Change {
		case update, reinstall, downgrade
	}

	var isBuild: Bool { tag.hasPrefix("build-") }

	var change: Change {
		if isBuild { return Change.update }
		return switch SelfUpdateManager.compare(version, Bundle.main.version) {
		case .orderedDescending: Change.update
		case .orderedSame: Change.reinstall
		case .orderedAscending: Change.downgrade
		}
	}
}

struct PostUpdateInfo: Identifiable, Equatable {
	let version: String
	let notes: String
	var id: String { version }
}

enum SelfUpdatePhase: Equatable {
	case idle
	case downloading(Double)
	case importing
	case signing
	case installing
	case done
	case signedReady
	case failed(String)
}

final class SelfUpdateManager: NSObject, ObservableObject {
	static let shared = SelfUpdateManager()

	@Published private(set) var latest: SelfUpdateRelease?
	@Published private(set) var latestSemver: SelfUpdateRelease?
	@Published private(set) var available: SelfUpdateRelease?
	@Published private(set) var isChecking = false
	private var _checkGeneration = 0
	private var _checkStartedAt: Date?
	@Published var phase: SelfUpdatePhase = .idle
	@Published var installProgress: Double = 0
	@Published var prompted: SelfUpdateRelease?
	@Published var postUpdate: PostUpdateInfo?
	/// Release whose card the user hid to browse normally. The
	/// update keeps running behind a floating pill; tapping the
	/// pill reopens the card. Nil while the card is up / dismissed.
	@Published private(set) var hiddenRelease: SelfUpdateRelease?
	/// True while any self-update card is on screen, whichever
	/// surface presented it (root prompt, Home, or Settings).
	/// The floating download bubble watches this so it never
	/// floats over the update card; it returns on close/hide.
	@Published private(set) var isCardShown = false

	var isCardHidden: Bool { hiddenRelease != nil }

	private let _repo = "MustafaMohammed12/WasmSign"
	private let _perPage = 30

	private enum Keys {
		static let autoCheck = "Feather.selfUpdateAutoCheck"
		static let ignored = "Feather.selfUpdateIgnored"
		static let lastCheck = "Feather.selfUpdateLastCheck"
		static let method = "Feather.selfUpdateMethod"
		static let baselineTag = "RyukSign.selfUpdateBaselineTag"
		static let notifiedTag = "RyukSign.selfUpdateNotifiedTag"
		static let lastRunVersion = "wasm.selfUpdate.lastRunVersion"
		static let pendingVersion = "wasm.selfUpdate.pendingVersion"
		static let pendingNotes = "wasm.selfUpdate.pendingNotes"
		static let preDownload = "wasm.selfUpdate.preDownload"
		static let releasesETag = "wasm.selfUpdate.releasesETag"
	}

	private var _continuations: [Int: CheckedContinuation<URL, Error>] = [:]
	/// Results of tasks that finished before anyone awaited
	/// them (reattached background task completing first, or
	/// cancellation landing before the continuation was
	/// stored): without this the await hung forever. Guarded
	/// by _downloadLock, consumed by _awaitTask.
	private var _completedDownloads: [Int: Result<URL, Error>] = [:]
	/// Bytes written per chunk, keyed by task description
	/// ("tag|index", or "tag" for the single download) so a
	/// retried chunk overwrites its own failed attempt instead
	/// of double-counting progress. Guarded by _downloadLock.
	private var _chunkBytes: [String: Int64] = [:]
	private var _chunkTotal: Int64 = 0
	/// Total bytes actually transferred by the current parallel
	/// attempt, retries included. Decides whether falling back
	/// to the single download is cheap or would re-download a
	/// substantial part of the update. Guarded by _downloadLock.
	private var _parallelBytesTransferred: Int64 = 0
	/// Tag of the download() call in flight; delegate progress
	/// from any other (stale/cancelled) task is ignored so it
	/// cannot inflate this attempt's progress. Guarded by
	/// _downloadLock.
	private var _activeDownloadTag: String?
	/// Last half-percent step reported to the main actor.
	private var _reportedProgressStep = -1
	private let _downloadLock = NSLock()
	var backgroundCompletionHandler: (() -> Void)?
	/// Real background session: pre-download/manual update keep
	/// downloading when the app is backgrounded/killed, instead
	/// of the old default session that died and restarted at 0.
	private lazy var _session: URLSession = {
		let c = URLSessionConfiguration.background(withIdentifier: "wasm.selfupdate.background")
		c.isDiscretionary = false
		c.sessionSendsLaunchEvents = true
		c.shouldUseExtendedBackgroundIdleMode = false
		c.waitsForConnectivity = true
		c.timeoutIntervalForRequest = 60
		c.timeoutIntervalForResource = 7200
		c.httpMaximumConnectionsPerHost = 6
		c.allowsExpensiveNetworkAccess = true
		c.allowsConstrainedNetworkAccess = true
		c.networkServiceType = .responsiveData
		let q = OperationQueue(); q.maxConcurrentOperationCount = 1
		return URLSession(configuration: c, delegate: self, delegateQueue: q)
	}()
	private var _flow: Task<Void, Never>?
	private var _isShown = false
	/// Presented-card count behind `isCardShown`: more than one
	/// surface can hold a card, and closing one must not
	/// restore the download bubble under another.
	private var _shownCardCount = 0
	/// Set on the main actor, read on the session delegate
	/// queue: both go through _downloadLock, like the task
	/// list the 4 parallel chunk downloads append/remove.
	private var _downloadEntryStorage: Download?
	private var _downloadEntry: Download? {
		get {
			_downloadLock.lock()
			defer { _downloadLock.unlock() }
			return _downloadEntryStorage
		}
		set {
			_downloadLock.lock()
			_downloadEntryStorage = newValue
			_downloadLock.unlock()
		}
	}
	private var _downloadTasks: [URLSessionDownloadTask] = []
	@Published private(set) var preDownloadProgress: Double = 0
	private var _lastSignedUpdate: Signed?
	private var _importedUpdate: AppInfoPresentable?
	private var _updatePackage: URL?
	private var _connectionTask: Task<Void, Error>?
	private var _preDownloadTask: Task<URL?, Never>?
	private var _preDownloadTag: String?
	/// Bumped on every start/cancel so a finishing task only
	/// clears the slot it still owns, never a same-tag restart.
	private var _preDownloadGeneration = 0
	private var _activeReleaseTag: String?
	/// Tag the user dismissed (Remind Later / tap outside) this
	/// session: foreground polling must not reopen it every cycle.
	/// A newer release still auto-opens.
	private var _dismissedPromptTag: String?
	/// GitHub said 403/429 with no quota left: fast polling pauses
	/// until the reset time instead of hammering the API every
	/// minute and keeping the limit exhausted. Guarded by
	/// _downloadLock because the fetch itself runs off-main.
	private var _rateLimitedUntil: Date?

	private var _isRateLimitedNow: Bool {
		_downloadLock.lock()
		defer { _downloadLock.unlock() }
		guard let until = _rateLimitedUntil else { return false }
		return Date() < until
	}

	private func _noteRateLimit(until: Date) {
		_downloadLock.lock()
		_rateLimitedUntil = until
		_downloadLock.unlock()
	}

	private override init() {
		super.init()
		_ = _session // reconnect background tasks after relaunch
		UserDefaults.standard.register(defaults: [Keys.autoCheck: true, Keys.method: SelfUpdateMethod.idevice.rawValue, Keys.preDownload: true])
	}

	// MARK: - Settings

	var isAutoCheckEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: Keys.autoCheck) }
		set { UserDefaults.standard.set(newValue, forKey: Keys.autoCheck) }
	}

	/// Download the update IPA in the background as soon as an
	/// update is found, so tapping Update only signs/installs.
	/// On by default (user-approved); turning it off cancels any
	/// pre-download and deletes the file.
	var isPreDownloadEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: Keys.preDownload) }
		set {
			UserDefaults.standard.set(newValue, forKey: Keys.preDownload)
			Task { @MainActor in if newValue { self.maybePreDownload() } else { self.cancelPreDownload() } }
		}
	}

	var ignoredVersions: Set<String> {
		Set(UserDefaults.standard.stringArray(forKey: Keys.ignored) ?? [])
	}

	func resolvedCertificate() -> CertificatePair? {
		Storage.shared.certificate(for: UserDefaults.standard.string(forKey: Storage.selfUpdateCertificateKey))
			?? Storage.shared.selectedCertificate
	}

	var method: SelfUpdateMethod {
		get {
			// Default is local iDevice; Server uses the built-in
			// local OTA server and needs no pairing file.
			SelfUpdateMethod(rawValue: UserDefaults.standard.integer(forKey: Keys.method)) ?? .idevice
		}
		set { UserDefaults.standard.set(newValue.rawValue, forKey: Keys.method); objectWillChange.send() }
	}

	/// Original Feather/RyukSign Server method: no external signing
	/// server exists. The update is signed on-device, then served by
	/// the app's built-in local OTA server (Fully Local TLS, or Semi
	/// Local with a hosted manifest) and iOS installs it from the
	/// itms-services prompt. The certificate never leaves the device.
	var isServerConfigured: Bool { true }

	var hasPairing: Bool {
		InstallConnection.current.isPaired
	}

	var canSelfInstall: Bool {
		switch method {
		case .server: return isServerConfigured
		case .idevice: return hasPairing
		}
	}

	func ignore(_ version: String) {
		if hiddenRelease?.version == version || hiddenRelease?.tag == version { hiddenRelease = nil }
		if prompted?.version == version || prompted?.tag == version { prompted = nil }
		if available?.version == version || available?.tag == version { Task { @MainActor in self.cancelPreDownload(deleteCachedIPA: true) } }
		var set = ignoredVersions
		set.insert(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	func unignore(_ version: String) {
		var set = ignoredVersions
		set.remove(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	// MARK: - Check

	@MainActor
	func checkOnLaunch() async {
		preparePostUpdateIfNeeded()
		guard isAutoCheckEnabled else { return }
		await check(autoPrompt: true)
	}

	/// While the process stays alive, keep watching for a release
	/// published mid-session, ticking every 60 seconds. The request
	/// is conditional (ETag), so an unchanged answer is a 304 that
	/// GitHub does not count against the unauthenticated rate limit.
	/// Foreground: the floating update card opens by itself, no
	/// close/reopen needed. Background/inactive but still alive
	/// (recently backgrounded, a download/audio session holding the
	/// process, …): post the local notification instead, when the
	/// background-notification toggles allow it. When keep-alive is
	/// running its own loop owns the background tick, so this loop
	/// stands down there instead of double-checking.
	@MainActor
	func watchWhileOpen() async {
		while !Task.isCancelled {
			try? await Task.sleep(nanoseconds: 60_000_000_000)
			guard !Task.isCancelled, isAutoCheckEnabled, !_isRateLimitedNow
			else { continue }
			if UIApplication.shared.applicationState == .active {
				await check(autoPrompt: true)
			} else if UpdateNotifications.backgroundChecksEnabled,
			          !BackgroundKeepAlive.shared.isRunning {
				await checkInBackground()
			}
		}
	}

	/// Close the auto-opened card without it reopening on the
	/// next foreground poll (same version, this session only).
	@MainActor
	func dismissPrompt() {
		// Hiding routes through here too (the presenter clears
		// its state): a hidden card is not a dismissal — the
		// pill stays as the way back, and polling must not
		// reopen the card over it.
		if hiddenRelease == nil {
			_dismissedPromptTag = prompted?.tag ?? available?.tag
		}
		prompted = nil
	}

	/// Hide the card to browse normally. A running update keeps
	/// going in the background (setShown no longer ends the flow
	/// while hidden); the floating pill reopens the card.
	@MainActor
	func hideCard(_ release: SelfUpdateRelease) {
		hiddenRelease = release
	}

	/// Pill tap: bring the hidden card back, exactly as it was
	/// (live progress, failure, or the What's New list).
	@MainActor
	func reopenCard() {
		guard let hiddenRelease else { return }
		self.hiddenRelease = nil
		_dismissedPromptTag = nil
		prompted = hiddenRelease
	}

	/// Open the floating card for a freshly detected update,
	/// unless the post-update card is up, this version was
	/// already dismissed this session, or an update is running.
	@MainActor
	private func _autoPromptIfNeeded() {
		guard postUpdate == nil, prompted == nil, hiddenRelease == nil, phase == .idle,
		      !isCardShown,
		      UIApplication.shared.applicationState == .active,
		      let available, available.tag != _dismissedPromptTag
		else { return }
		prompted = available
	}

	/// Watusi-style post-update card: first launch on a new version
	/// (not a fresh install) shows what changed, once.
	@MainActor
	func preparePostUpdateIfNeeded() {
		// Update files never live in the Library: sweep any copy
		// a previous version left behind (e.g. the process was
		// replaced before its own cleanup could run).
		purgeLibraryUpdateCopies()
		let defaults = UserDefaults.standard
		let current = Bundle.main.version
		guard let last = defaults.string(forKey: Keys.lastRunVersion) else {
			defaults.set(current, forKey: Keys.lastRunVersion)
			return
		}
		guard last != current, postUpdate == nil else { return }
		let notes = defaults.string(forKey: Keys.pendingVersion) == current
			? (defaults.string(forKey: Keys.pendingNotes) ?? "") : ""
		postUpdate = PostUpdateInfo(version: current, notes: notes)
	}

	@MainActor
	func markPostUpdateSeen() {
		let defaults = UserDefaults.standard
		defaults.set(Bundle.main.version, forKey: Keys.lastRunVersion)
		defaults.removeObject(forKey: Keys.pendingVersion)
		defaults.removeObject(forKey: Keys.pendingNotes)
		postUpdate = nil
		_autoPromptIfNeeded()
	}

	/// Delete this run's imported/signed copies + install package
	/// from the Library and disk, right away. The downloaded IPA
	/// itself is deliberately kept in the update cache: if signing
	/// or installing failed, Try Again reuses it instead of
	/// downloading the whole update again. It is only removed
	/// after a successful install, on ignore/supersede, or when
	/// validation proves it corrupt. Records go first via Storage;
	/// files are removed synchronously here because the app may
	/// close for the update immediately after.
	@MainActor
	func deleteUpdateFiles() {
		let apps: [AppInfoPresentable] = [_importedUpdate, _lastSignedUpdate].compactMap { $0 }
		let directories = apps.compactMap { Storage.shared.getUuidDirectory(for: $0) }
		_importedUpdate = nil
		_lastSignedUpdate = nil
		if !apps.isEmpty { Storage.shared.deleteApps(apps) }
		directories.forEach { try? FileManager.default.removeItem(at: $0) }
		if let package = _updatePackage {
			_updatePackage = nil
			// ArchiveHandler's FeatherInstall_<uuid> work directory.
			try? FileManager.default.removeItem(at: package.deletingLastPathComponent())
		}
		if !apps.isEmpty {
			FileLogger.log("Update files deleted from Library", category: "update")
		}
	}

	/// Any Library entry that is Wasmio itself is an update
	/// leftover; it is deleted on sight, never kept.
	@MainActor
	func purgeLibraryUpdateCopies() {
		guard let bundleId = Bundle.main.bundleIdentifier else { return }
		let tracked = Set([_importedUpdate?.uuid, _lastSignedUpdate?.uuid].compactMap { $0 })
		let leftovers = Storage.shared.getAllApps().filter {
			($0.identifier == bundleId || $0.originalIdentifier == bundleId)
				&& !tracked.contains($0.uuid ?? "")
		}
		guard !leftovers.isEmpty else { return }
		let directories = leftovers.compactMap { Storage.shared.getUuidDirectory(for: $0) }
		Storage.shared.deleteApps(leftovers)
		directories.forEach { try? FileManager.default.removeItem(at: $0) }
		FileLogger.log("Purged \(leftovers.count) leftover update cop\(leftovers.count == 1 ? "y" : "ies") from Library", category: "update")
	}

	/// Notification tap: refresh, then show the floating update card.
	@MainActor
	func promptFromNotification() async {
		await check()
		hiddenRelease = nil
		prompted = available
	}

	/// Background wake: same fork-release check, but the local
	/// notification only fires when update notifications are enabled
	/// (the caller already gates on the background toggle).
	@MainActor
	func checkInBackground() async {
		guard isAutoCheckEnabled, !_isRateLimitedNow else { return }
		await check()
		guard let available, UpdateNotifications.isEnabled else { return }
		let defaults = UserDefaults.standard
		guard defaults.string(forKey: Keys.notifiedTag) != available.tag else { return }
		let content = UNMutableNotificationContent()
		content.title = "Wasmio"
content.body = "Update \(available.version) available"
		content.sound = .default
		NotificationRouter.configure(content, kind: .selfUpdate, route: .selfUpdate)
		// Only remember the tag after the post succeeds, so a
		// failed/unauthorized attempt can retry next wake.
		do {
			try await UNUserNotificationCenter.current().add(
				UNNotificationRequest(identifier: "ryuksign-update.\(available.tag)", content: content, trigger: nil))
			defaults.set(available.tag, forKey: Keys.notifiedTag)
		} catch {
			Logger.misc.error("Self-update notification failed: \(error.localizedDescription)")
		}
	}

	@MainActor
	func check(autoPrompt: Bool = false) async {
		// A check frozen by iOS suspension mid-fetch must not
		// block every later background check forever.
		let stale = isChecking
			&& (_checkStartedAt.map { Date().timeIntervalSince($0) > 600 } ?? true)
		guard !isChecking || stale else { return }
		isChecking = true
		_checkGeneration += 1
		let generation = _checkGeneration
		_checkStartedAt = Date()
		defer {
			if _checkGeneration == generation {
				isChecking = false
				_checkStartedAt = nil
			}
		}

		do {
			// Nil means GitHub answered 304 Not Modified: the
			// releases we already hold are still current, so keep
			// latest/available as they are and still run the
			// prompt/pre-download logic below.
			if let releases = try await _fetchLatestForCheck() {
				// Prereleases never become `latest`: a staging
				// build must not auto-prompt, pre-download or
				// notify every installed copy. They stay visible
				// (and manually installable) in All Versions,
				// which fetches the full list itself.
				let stable = releases.filter { !$0.isPrerelease }
				// Latest is the highest stable version, never a
				// silent fallback to an older downloadable one:
				// when the newest asset is missing/unrecognised
				// recomputeAvailable offers nothing instead of
				// prompting a downgrade-path release.
				latest = stable.max {
					Self.compare($0.version, $1.version) == .orderedAscending
				}
				latestSemver = stable.filter(\.isSemver).max {
					Self.compare($0.version, $1.version) == .orderedAscending
				}
			}
			UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
			recomputeAvailable()
			maybePreDownload()
			if autoPrompt { _autoPromptIfNeeded() }
		} catch {
			Logger.misc.error("Self-update check failed: \(error.localizedDescription)")
		}
	}

	private func recomputeAvailable() {
		// Prerelease guard repeated here so a held `latest`
		// can never reach available/auto-prompt/pre-download/
		// notification, whatever path set it.
		guard let candidate = latest, candidate.downloadURL != nil,
		      !candidate.isPrerelease,
		      !ignoredVersions.contains(candidate.tag),
		      !ignoredVersions.contains(candidate.version)
		else { available = nil; return }

		if candidate.isBuild {
			// Fork builds are tagged build-YYYYMMDD-HHMM-<sha>, not
			// semver, so "newer" is decided by build identity/date.
			let defaults = UserDefaults.standard
			let embeddedCommit = Bundle.main.object(forInfoDictionaryKey: "RyukSignBuildCommit") as? String
			let embeddedDate = (Bundle.main.object(forInfoDictionaryKey: "RyukSignBuildDate") as? String)
				.flatMap(Self.parseBuildDate)
			if let embeddedCommit, !embeddedCommit.isEmpty,
			   candidate.tag.hasSuffix("-" + embeddedCommit) {
				defaults.set(candidate.tag, forKey: Keys.baselineTag)
				available = nil
				return
			}
			if let embeddedDate, let published = candidate.publishedAt {
				// Same-commit release is handled above; any other
				// release published after this build started is newer.
				available = published > embeddedDate ? candidate : nil
				return
			}
			// Builds installed before build identity was embedded:
			// seed the baseline once instead of false-prompting for
			// the build already installed; the next release prompts.
			guard let baseline = defaults.string(forKey: Keys.baselineTag) else {
				defaults.set(candidate.tag, forKey: Keys.baselineTag)
				available = nil
				return
			}
			available = candidate.tag > baseline ? candidate : nil
			return
		}

		guard Self.isSemver(Bundle.main.version) else { available = nil; return }
		let isNewer = SelfUpdateManager.compare(candidate.version, Bundle.main.version) == .orderedDescending
		available = isNewer ? candidate : nil
		if !isNewer {
			// Already on this version (or newer): never keep showing
			// its update card/pill after a successful update.
			if let prompted, SelfUpdateManager.compare(prompted.version, Bundle.main.version) != .orderedDescending {
				self.prompted = nil
			}
			if let hiddenRelease, SelfUpdateManager.compare(hiddenRelease.version, Bundle.main.version) != .orderedDescending {
				self.hiddenRelease = nil
			}
			_dismissedPromptTag = candidate.tag
		}
	}

	static func parseBuildDate(_ raw: String) -> Date? {
		let f = DateFormatter()
		f.locale = Locale(identifier: "en_US_POSIX")
		f.timeZone = TimeZone(secondsFromGMT: 0)
		f.dateFormat = "yyyyMMddHHmm"
		return f.date(from: raw)
	}

	// MARK: - Background pre-download

	private var _preDownloadDirectory: URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("SelfUpdatePreDownload", isDirectory: true)
	}

	private func _preDownloadFile(for release: SelfUpdateRelease) -> URL {
		_preDownloadDirectory.appendingPathComponent("\(release.tag).ipa")
	}

	private func _hasDownloadedIPAFile(for release: SelfUpdateRelease) -> Bool {
		let file = _preDownloadFile(for: release)
		guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
		      size.int64Value > 0 else { return false }
		return release.assetSize <= 0 || size.int64Value == release.assetSize
	}

	/// Whether a downloaded IPA is already on disk for this
	/// release (size-checked only; full validation runs before
	/// it is reused). Drives the card's "Downloaded" label so a
	/// retry never looks like another full download.
	func hasDownloadedIPA(for release: SelfUpdateRelease) -> Bool {
		_hasDownloadedIPAFile(for: release)
	}

	/// Full cache validation, off the main actor. Hard gates:
	/// exact asset size and a structurally sound IPA (central
	/// directory parses to the end, one Payload app with an
	/// Info.plist). The GitHub asset SHA-256 is ADVISORY only:
	/// a mismatch, a malformed digest, or a hashing failure is
	/// logged and the structurally sound, exact-size download
	/// (fetched over TLS from GitHub) is still accepted.
	///
	/// Root lesson (v6.26 -> v6.27 bootstrap brick): the old
	/// validator treated FileHandle's nil-at-EOF as corruption,
	/// so EVERY digest-carrying update was deleted as "corrupt"
	/// and the installed copy could never self-update to the
	/// fixed build. A checksum must never be able to brick the
	/// update path itself; size + structure decide, digest only
	/// warns. (GitHub computes a digest for every newly uploaded
	/// asset, so there is no server-side way to make an old
	/// strict validator pass — prevention is the only fix.)
	private static func _isValidDownloadedIPA(_ file: URL, size: Int64, digest: String?) -> Bool {
		guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
		      values.isRegularFile == true,
		      let fileSize = values.fileSize, fileSize > 0,
		      size <= 0 || Int64(fileSize) == size,
		      ZipListing.isValidIPA(file)
		else { return false }

		guard let digest else { return true }
		let expected = digest.lowercased()
			.replacingOccurrences(of: "sha256:", with: "")
		guard expected.count == 64,
		      expected.allSatisfy({ $0.isHexDigit })
		else {
			FileLogger.log("Update digest malformed; accepting exact-size structurally valid IPA", category: "update")
			return true
		}
		guard let handle = try? FileHandle(forReadingFrom: file) else {
			FileLogger.log("Update digest check could not open file; accepting exact-size structurally valid IPA", category: "update")
			return true
		}
		defer { try? handle.close() }
		var hasher = SHA256()
		while true {
			// FileHandle.read(upToCount:) returns nil at EOF;
			// that is the normal end of the file, not corruption.
			let chunk: Data?
			do {
				chunk = try handle.read(upToCount: 1_048_576)
			} catch {
				FileLogger.log("Update digest check read failed; accepting exact-size structurally valid IPA", category: "update")
				return true
			}
			guard let chunk, !chunk.isEmpty else { break }
			hasher.update(data: chunk)
		}
		let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
		if actual != expected {
			FileLogger.log("Update digest mismatch (expected \(expected), got \(actual)); accepting exact-size structurally valid IPA", category: "update")
		}
		return true
	}

	private func _validateDownloadedIPA(_ file: URL, for release: SelfUpdateRelease) async -> Bool {
		let size = release.assetSize
		let digest = release.assetDigest
		return await Task.detached(priority: .utility) {
			SelfUpdateManager._isValidDownloadedIPA(file, size: size, digest: digest)
		}.value
	}

	/// The cached IPA for a retry, validated. A missing file is
	/// just a cache miss; a present-but-corrupt file is the only
	/// thing deleted here, so the next attempt downloads fresh
	/// instead of failing on the same bad bytes forever. A valid
	/// file is never cleared by an install failure.
	private func _validatedCachedIPA(for release: SelfUpdateRelease) async -> URL? {
		let file = _preDownloadFile(for: release)
		guard FileManager.default.fileExists(atPath: file.path) else { return nil }
		guard await _validateDownloadedIPA(file, for: release) else {
			try? FileManager.default.removeItem(at: file)
			FileLogger.log("Cached update \(release.version) was corrupt and was cleared; it will download again", category: "update")
			return nil
		}
		return file
	}

	/// Move a finished download into the update cache after
	/// validating it, replacing any older cached copy. The
	/// cache holds one update at a time so retries never pile
	/// up 100 MB files. A corrupt download is deleted and
	/// reported instead of being imported.
	private func _storeDownloadedIPA(_ downloaded: URL, for release: SelfUpdateRelease) async throws -> URL {
		guard await _validateDownloadedIPA(downloaded, for: release) else {
			try? FileManager.default.removeItem(at: downloaded)
			throw NSError(domain: "SelfUpdate", code: -12, userInfo: [NSLocalizedDescriptionKey: "The downloaded update was corrupt and was cleared. Try again to download it fresh."])
		}
		let file = _preDownloadFile(for: release)
		do {
			try FileManager.default.createDirectory(at: _preDownloadDirectory, withIntermediateDirectories: true)
			if downloaded.standardizedFileURL != file.standardizedFileURL {
				try? FileManager.default.removeItem(at: file)
				do {
					try FileManager.default.moveItem(at: downloaded, to: file)
				} catch {
					try FileManager.default.copyItem(at: downloaded, to: file)
					try? FileManager.default.removeItem(at: downloaded)
				}
			}
			// One cached update at a time: drop other tags' IPAs
			// and stale resume data, keep this release's file.
			let cached = (try? FileManager.default.contentsOfDirectory(at: _preDownloadDirectory, includingPropertiesForKeys: nil)) ?? []
			for other in cached where other.standardizedFileURL != file.standardizedFileURL
				&& (other.pathExtension == "ipa" || other.pathExtension == "resume") {
				try? FileManager.default.removeItem(at: other)
			}
			return file
		} catch {
			try? FileManager.default.removeItem(at: downloaded)
			throw error
		}
	}

	/// Start (or keep) the background download for the available
	/// update. The file lives in Caches, never in the Library,
	/// and stays there for retries until the update installs,
	/// is ignored, or is superseded by a newer release.
	@MainActor
	func maybePreDownload() {
		guard isPreDownloadEnabled, phase == .idle, let release = available, let url = release.downloadURL else {
			if available == nil { cancelPreDownload(deleteCachedIPA: true) }
			return
		}
		if _preDownloadTag == release.tag, _preDownloadTask != nil { return }
		// Already downloaded (task/tag are cleared on completion):
		// don't restart just to re-validate the same cached IPA
		// on every check. Full validation still runs before reuse.
		let alreadyDownloaded = _hasDownloadedIPAFile(for: release)
		// Only a different release supersedes the cache. After a
		// relaunch _preDownloadTag is nil while the downloaded
		// IPA is still on disk — deleting here would force the
		// exact re-download the retry cache exists to avoid. A
		// different release still in flight is always stopped,
		// cached file or not: its store step deletes other
		// tags' IPAs, including this release's.
		if let tag = _preDownloadTag, tag != release.tag {
			cancelPreDownload(deleteCachedIPA: !alreadyDownloaded)
		} else {
			_cancelPreDownloadTask()
		}
		if alreadyDownloaded { return }
		_preDownloadTag = release.tag
		_preDownloadGeneration += 1
		let generation = _preDownloadGeneration
		_preDownloadTask = Task { [weak self] in
			guard let self else { return nil }
			// Clear task/tag on completion — success, failure or
			// cancellation — so a failed pre-download can retry on
			// the next check instead of looking in-flight forever.
			// Only if this task still owns the slot: a newer
			// pre-download must not be cleared by this one ending.
			defer {
				if self._preDownloadGeneration == generation,
				   self._preDownloadTag == release.tag {
					self._preDownloadTask = nil
					self._preDownloadTag = nil
				}
			}
			if let cached = await self._validatedCachedIPA(for: release) {
				return cached
			}
			do {
				let downloaded = try await self.download(from: url, tag: release.tag, size: release.assetSize)
				try Task.checkCancellation()
				let file = try await self._storeDownloadedIPA(downloaded, for: release)
				FileLogger.log("Update \(release.version) pre-downloaded in background", category: "update")
				return file
			} catch {
				FileLogger.log("Update pre-download stopped: \(Self.describe(error))", category: "update")
				return nil
			}
		}
	}

	@MainActor
	private func _cancelPreDownloadTask() {
		_preDownloadGeneration += 1
		_preDownloadTask?.cancel()
		_preDownloadTask = nil
		_preDownloadTag = nil
	}

	/// Cancelling the background download never deletes an
	/// already-downloaded IPA by itself — that file is the
	/// retry cache. It is only cleared when the update is
	/// ignored, superseded, or no longer available, and only
	/// while idle: a check/ignore landing mid-download, signing
	/// or install must not delete the cache that flow is using.
	@MainActor
	func cancelPreDownload(deleteCachedIPA: Bool = false) {
		_cancelPreDownloadTask()
		if deleteCachedIPA, phase == .idle {
			try? FileManager.default.removeItem(at: _preDownloadDirectory)
		}
	}

	/// The already-downloaded IPA for this release, if any:
	/// waits for an in-flight background download instead of
	/// starting a second one, and reuses the validated cache
	/// file on a retry after a signing/install failure — with
	/// background pre-download on or off, since the file was
	/// already paid for. Nil means download normally.
	@MainActor
	private func _downloadedIPA(for release: SelfUpdateRelease) async -> URL? {
		if let tag = _preDownloadTag, tag != release.tag {
			// A different release is pre-downloading; stop it so
			// it cannot compete with (or clear) this update.
			_cancelPreDownloadTask()
		} else if _preDownloadTag == release.tag, let task = _preDownloadTask {
			phase = .downloading(preDownloadProgress)
			_ = await task.value
			if _preDownloadTag == release.tag {
				_preDownloadTask = nil
				_preDownloadTag = nil
			}
		}
		guard let file = await _validatedCachedIPA(for: release) else { return nil }
		phase = .downloading(1)
		FileLogger.log("Update \(release.version): reusing downloaded IPA, no re-download", category: "update")
		return file
	}

	// MARK: - Releases fetch (paginated)

	/// Full page for All Versions: always unconditional, so
	/// pagination sees the real list. Cache is bypassed — a stale
	/// URLCache copy must never hide a just-published release.
	func fetchReleases(page: Int) async throws -> [SelfUpdateRelease] {
		let result = try await _requestReleases(page: page, perPage: _perPage, etag: nil, timeout: 20)
		return result.releases ?? []
	}

	/// The update check's own fetch: only the newest few releases
	/// (the check needs the latest, not the archive), cache
	/// bypassed, and conditional on the stored ETag so the
	/// 60-second polling tick is normally a 304 — which GitHub
	/// does not count against the 60/hour unauthenticated limit.
	/// Returns nil on 304 (unchanged). The ETag is only sent when
	/// this process already holds the releases it describes: after
	/// a relaunch `latest` is empty, so the first check fetches
	/// for real instead of trusting a 304 against nothing.
	@MainActor
	private func _fetchLatestForCheck() async throws -> [SelfUpdateRelease]? {
		let etag = latest != nil
			? UserDefaults.standard.string(forKey: Keys.releasesETag)
			: nil
		let result = try await _requestReleases(page: 1, perPage: 10, etag: etag, timeout: 10)
		if let newETag = result.etag {
			UserDefaults.standard.set(newETag, forKey: Keys.releasesETag)
		}
		return result.releases
	}

	/// One releases request. `releases` is nil exactly when GitHub
	/// answered 304 to the conditional request. A 403/429 with the
	/// quota exhausted records the reset time so fast polling
	/// backs off instead of keeping the limit pinned at zero.
	private func _requestReleases(
		page: Int, perPage: Int, etag: String?, timeout: TimeInterval
	) async throws -> (releases: [SelfUpdateRelease]?, etag: String?) {
		var comps = URLComponents(string: "https://api.github.com/repos/\(_repo)/releases")!
		comps.queryItems = [
			URLQueryItem(name: "per_page", value: String(perPage)),
			URLQueryItem(name: "page", value: String(page))
		]
		var request = URLRequest(url: comps.url!, timeoutInterval: timeout)
		request.cachePolicy = .reloadIgnoringLocalCacheData
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		if let etag {
			request.setValue(etag, forHTTPHeaderField: "If-None-Match")
		}
		if let token = GitHubTokenStore.token {
			request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		}

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse else {
			throw NSError(domain: "SelfUpdate", code: -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Couldn't reach GitHub releases.")])
		}
		if http.statusCode == 304 {
			return (nil, http.value(forHTTPHeaderField: "ETag") ?? etag)
		}
		guard (200..<300).contains(http.statusCode) else {
			if http.statusCode == 403 || http.statusCode == 429 {
				_noteRateLimitIfExhausted(http)
			}
			throw NSError(domain: "SelfUpdate", code: http.statusCode,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Couldn't reach GitHub releases.")])
		}

		let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
		return (raw.compactMap(Self.parse), http.value(forHTTPHeaderField: "ETag"))
	}

	private func _noteRateLimitIfExhausted(_ http: HTTPURLResponse) {
		let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
		guard http.statusCode == 429 || remaining == "0" else { return }
		if let retryAfter = http.value(forHTTPHeaderField: "Retry-After"),
		   let seconds = TimeInterval(retryAfter) {
			_noteRateLimit(until: Date(timeIntervalSinceNow: seconds))
		} else if let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
		          let epoch = TimeInterval(reset) {
			_noteRateLimit(until: Date(timeIntervalSince1970: epoch))
		} else {
			_noteRateLimit(until: Date(timeIntervalSinceNow: 5 * 60))
		}
	}

	private static func parse(_ json: [String: Any]) -> SelfUpdateRelease? {
		guard
			let id = json["id"] as? Int,
			let tag = json["tag_name"] as? String
		else { return nil }

		let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
		guard version.first?.isNumber == true || tag.hasPrefix("build-") else { return nil }
		guard (json["draft"] as? Bool) != true else { return nil }

		let assets = json["assets"] as? [[String: Any]] ?? []
		// Exact asset names only: Wasmio.ipa (current name,
		// preferred), the legacy WasmSign.ipa names older
		// releases shipped under (v6.29 shipped the versioned
		// form, and the old guard silently made its own update
		// undownloadable), or RyukSign.ipa on old releases
		// (<= v5.7). Never "any .ipa" — a stray asset must not
		// become the self-update download. The identity guard
		// in importAndSign is the second gate.
		// NOTE for publishing: releases must attach BOTH
		// Wasmio.ipa and WasmSign.ipa (identical file) while
		// installed copies older than v6.38 are in the wild —
		// they only recognise the legacy name.
		let acceptedNames = [
			"Wasmio.ipa",
			"Wasmio-v\(version).ipa",
			"Wasmio-\(version).ipa",
			"WasmSign.ipa",
			"WasmSign-v\(version).ipa",
			"WasmSign-\(version).ipa",
			"RyukSign.ipa",
		]
		let ipa = acceptedNames.lazy.compactMap { name in
			assets.first { ($0["name"] as? String) == name }
		}.first
		let downloadURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)
		let assetSize = (ipa?["size"] as? NSNumber)?.int64Value ?? 0
		let assetDigest = ipa?["digest"] as? String

		var published: Date?
		if let str = json["published_at"] as? String {
			published = ISO8601DateFormatter().date(from: str)
		}

		return SelfUpdateRelease(
			id: id,
			tag: tag,
			version: version,
			title: (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
			notes: (json["body"] as? String) ?? "",
			publishedAt: published,
			downloadURL: downloadURL,
			releaseURL: (json["html_url"] as? String).flatMap(URL.init),
			isPrerelease: (json["prerelease"] as? Bool) ?? false,
			assetSize: assetSize,
			assetDigest: assetDigest,
			isSemver: Self.isSemver(version)
		)
	}

	static func isSemver(_ version: String) -> Bool {
		version.range(of: #"^\d+(\.\d+)+$"#, options: .regularExpression) != nil
	}

	// MARK: - Version compare

	static func compare(_ a: String, _ b: String) -> ComparisonResult {
		func parts(_ s: String) -> [Int] {
			s.split(whereSeparator: { $0 == "." || $0 == "-" }).map { Int($0) ?? 0 }
		}
		let l = parts(a), r = parts(b)
		for i in 0..<max(l.count, r.count) {
			let lv = i < l.count ? l[i] : 0
			let rv = i < r.count ? r[i] : 0
			if lv != rv { return lv < rv ? .orderedAscending : .orderedDescending }
		}
		return .orderedSame
	}

	// MARK: - Install

	/// One cancellable task per run, cancelling on sheet dismiss stops the poll republishing
	@MainActor
	func beginUpdate(to release: SelfUpdateRelease) {
		// One flow at a time: a double-tap or the Settings
		// card plus root card must not run two downloads/
		// signs/installs that delete each other's copies.
		switch phase {
		case .idle, .failed(_), .done: break
		default: return
		}
		hiddenRelease = nil
		_activeReleaseTag = release.tag
		// Leave .idle immediately, before the flow task runs:
		// until prepareSignedUpdate set .downloading, a second
		// tap passed the guard above and a check tick could
		// start a competing pre-download, so the update could
		// download twice. Starting at the pre-download progress
		// keeps the card truthful when it is already partway.
		// performUpdate's failure paths still set .failed.
		phase = .downloading(preDownloadProgress)
		purgeLibraryUpdateCopies()
		UserDefaults.standard.set(release.version, forKey: Keys.pendingVersion)
		UserDefaults.standard.set(release.notes, forKey: Keys.pendingNotes)
		_flow?.cancel()
		_flow = Task { await performUpdate(to: release) }
	}

	/// Whether the card is up. Closing it ends a cancellable
	/// flow; hiding it (Hide button / tap outside while working)
	/// leaves the update running behind the floating pill.
	@MainActor
	func setShown(_ isShown: Bool) {
		_shownCardCount = isShown
			? _shownCardCount + 1
			: max(0, _shownCardCount - 1)
		_isShown = _shownCardCount > 0
		if isCardShown != _isShown { isCardShown = _isShown }
		if !_isShown, !isCardHidden, phase != .installing { endFlow() }
	}

	@MainActor
	private func _finish(_ result: SelfUpdatePhase) {
		if isCardHidden {
			// Keep the outcome on the pill: failure toasts and
			// stays reopenable with its message + Try Again,
			// signedReady waits for the user, done needs no pill
			// (the app is closing for the update anyway).
			if case .failed(let message) = result { Toast.error(message) }
			if case .done = result { hiddenRelease = nil; phase = .idle; return }
			phase = result
			return
		}
		if case .failed(let message) = result, !_isShown { Toast.error(message) }
		phase = _isShown ? result : .idle
	}

	@MainActor
	func endFlow() {
		hiddenRelease = nil
		_flow?.cancel()
		_flow = nil
		phase = .idle
		installProgress = 0
	}

	@MainActor
	func performUpdate(to release: SelfUpdateRelease) async {
		guard let certificate = resolvedCertificate() else {
			phase = .failed(String.localized("No signing certificate selected. Choose one in Update settings."))
			return
		}

		// Installation options stay exactly as set in Settings:
		// an update never rewrites the chosen installation method.

		installProgress = 0
		FileLogger.log("Update \(release.version) [\(method == .server ? "server" : "idevice")] cert=\(certificate.nickname ?? Storage.shared.getProvisionFileDecoded(for: certificate)?.Name ?? "?")", category: "update")

		let keepAlive = BackgroundTaskManager(
			taskName: "SelfUpdate",
			expirationTitle: .localized("Update continuing"),
			expirationBody: .localized("The update will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		do {
			if method == .server {
				do {
					let installed = try await installViaServer(release: release, certificate: certificate)
					guard !Task.isCancelled else {
						// Clean up unless a newer flow already owns
						// the tracked copies (phase left .idle).
						if phase == .idle { deleteUpdateFiles() }
						return
					}
					if installed { _finish(.done); return }
					throw NSError(domain: "SelfUpdate", code: -8, userInfo: [NSLocalizedDescriptionKey: String.localized("iOS didn't start the server install.")])
				} catch {
					// No silent method switch: the update uses the
					// method chosen in Settings or it stops. The
					// signed copies are deleted, but the downloaded
					// IPA stays cached so a retry installs it again
					// without downloading it again.
					FileLogger.error("Server update failed: \(Self.describe(error))", category: "update")
					throw error
				}
			} else {
				// Local flow: download (visible in Downloads) ->
				// sign with remembered certificate/settings -> install.
				// The import/signed copies are deleted as soon as
				// the install is handed off (or the flow stops);
				// they never stay in the Library. The downloaded
				// IPA stays cached for a retry after a failure.
				let installed = try await installLocally(release: release, fallbackCertificate: certificate)
				guard installed else {
					if !Task.isCancelled || phase == .idle { deleteUpdateFiles() }
					return
				}
				_finish(.done)
			}
		} catch {
			// Failed or cancelled: signed copies go immediately;
			// the downloaded IPA stays cached for the retry. A
			// cancelled flow whose replacement already started
			// (Cancel, then Update again) must not delete the
			// new flow's copies out from under it.
			if !Task.isCancelled || phase == .idle { deleteUpdateFiles() }
			// Whoever cancelled already reset the phase, maybe for the next run
			guard !Task.isCancelled else { return }
			let isBlocked = method == .idevice ? await LoopbackVPN.isBlockedOnMobileData() : false
			let reason = isBlocked ? LoopbackVPN.mobileDataMessage : Self.describe(error)
			Logger.misc.error("Self-update failed: \(reason)")
			FileLogger.error("Failed: version=\(release.version) — \(reason)", category: "update")
			_finish(.failed(reason))
		}
	}

	/// IDeviceSwift errors hide their text behind no LocalizedError, so reflect out the real message.
	static func describe(_ error: Error) -> String {
		var message: String?
		var code: Int?
		for child in Mirror(reflecting: error).children {
			if child.label == "_message", let value = child.value as? String, !value.isEmpty { message = value }
			if child.label == "_code", let value = child.value as? Int32 { code = Int(value) }
		}
		guard let message else { return error.localizedDescription }
		if let code, code != 0, code != -7001 { return "\(message) (\(code))" }
		return message
	}

	@MainActor
	private func installViaServer(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> Bool {
		// Replicates the original Feather Server install: sign
		// on-device, archive, serve manifest+payload from the
		// built-in local server, open the itms-services link and
		// let iOS prompt/install. No pairing file needed; the
		// signing certificate is never uploaded anywhere.
		let signed = try await prepareSignedUpdate(release: release, fallbackCertificate: certificate)
		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: false)
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()
		_updatePackage = package
		try Task.checkCancellation()

		let server = try ServerInstaller(app: signed, viewModel: viewModel)
		server.packageUrl = package
		if let failure = server.startupError { throw failure }
		// Manifest hosting and the reachability self-check are
		// independent network waits; run them together instead
		// of one after the other.
		async let manifest: URL? = server.getServerMethod() == 1
			? await ManifestService.resolve(for: signed, payload: server.payloadEndpoint)
			: nil
		async let checkFailure: Error? = server.selfCheck()
		server.manifestUrl = await manifest
		if let failure = await checkFailure { throw failure }
		try Task.checkCancellation()

		let link = server.getServerMethod() == 1 ? server.iTunesLinkExternal : server.iTunesLink
		guard let link, let url = URL(string: link) else {
			throw NSError(domain: "SelfUpdate", code: -6, userInfo: [NSLocalizedDescriptionKey: String.localized("Could not build the installation link, check your connection and try again.")])
		}
		// Opening itms-services while the update card is still
		// presenting (or the app is momentarily inactive) can
		// report success yet never show iOS's install prompt —
		// the classic first-attempt failure that only worked on
		// Try Again. Wait for a settled, active app first; the
		// server is already proven reachable by selfCheck above
		// (fully-local) or by the manifest probe (semi-local).
		await _waitUntilActiveForInstallPrompt()
		try Task.checkCancellation()
		FileLogger.log("Server update \(release.version): opening OTA install link", category: "update")
		guard await UIApplication.shared.open(url) else {
			// Fall back to the server's own redirect page.
			guard await UIApplication.shared.open(server.pageEndpoint) else { return false }
			return await pollInstallProgress(keepingAlive: server, viewModel: viewModel, retryURL: server.pageEndpoint)
		}
		return await pollInstallProgress(keepingAlive: server, viewModel: viewModel, retryURL: url)
	}

	/// Bounded wait for the app to be active, plus a short settle
	/// so the card's presentation animation is finished before
	/// iOS is asked to put its install prompt over it.
	@MainActor
	private func _waitUntilActiveForInstallPrompt() async {
		let deadline = Date().addingTimeInterval(5)
		while UIApplication.shared.applicationState != .active,
		      Date() < deadline,
		      !Task.isCancelled {
			try? await Task.sleep(nanoseconds: 100_000_000)
		}
		try? await Task.sleep(nanoseconds: 350_000_000)
	}

	/// False when the install never starts, like after a dismissed prompt.
	/// The payload is only fetched after the user taps Install on the
	/// iOS prompt, so a fully delivered payload means the install is
	/// handed off: close the app completely (foreground and background)
	/// so iOS replaces it instead of waiting on the running copy. The
	/// local server must stay alive until then — closing earlier would
	/// cut the download installd is pulling from it.
	@MainActor
	private func pollInstallProgress(keepingAlive server: ServerInstaller? = nil, viewModel: InstallerStatusViewModel? = nil, retryURL: URL? = nil) async -> Bool {
		_ = server // local OTA server must outlive the install prompt
		// Track the copy being installed, not the running one:
		// across the bundle-ID move they differ, and polling the
		// running ID would never see the new app install.
		guard let bundleId = _lastSignedUpdate?.identifier ?? Bundle.main.bundleIdentifier else { return false }
		let replacesRunningApp = bundleId == Bundle.main.bundleIdentifier
		let installedBefore = InstalledAppState.current(for: bundleId)
		var started = false
		var peak = 0.0
		var deliveredAt: Date?
		var didRetryOpen = false
		var lastOpenAt = Date()
		let pollStart = Date()
		while Date().timeIntervalSince(pollStart) < 600 && !Task.isCancelled {
			let raw = UIApplication.installProgress(for: bundleId) ?? 0
			if raw > 0 { started = true }
			peak = max(peak, raw)
			if deliveredAt == nil, (viewModel?.uploadProgress ?? 0) >= 1 {
				deliveredAt = Date()
				FileLogger.log("Update payload delivered to iOS, closing app so the update applies", category: "update")
			}
			_setInstallProgress(started ? min(1, max(0, (raw - 0.6) / 0.3)) : 0)
			// Short grace for installd to settle (or re-request a
			// range) before the process goes away for good.
			if let deliveredAt, Date().timeIntervalSince(deliveredAt) > 1 {
				// A different-identity copy installs beside this
				// one; closing would only hide the backup/restore
				// guidance in the copy the user is standing in.
				if replacesRunningApp { _closeForUpdate() } else { deleteUpdateFiles() }
				return true
			}
			if started && raw == 0 {
				// Progress resetting to 0 is also how a rejected
				// install ends. Only call it done when installd
				// got far enough to accept the app (the same
				// 0.85 gate AppInstaller uses) or the installed
				// copy actually changed.
				let after = InstalledAppState.current(for: bundleId)
				guard peak >= 0.85 || (after != nil && after != installedBefore) else {
					FileLogger.error("Server update install ended at peak \(peak) without replacing the app", category: "update")
					return false
				}
				_setInstallProgress(1)
				if replacesRunningApp { _closeForUpdate() } else { deleteUpdateFiles() }
				return true
			}
			// No manifest fetch, no payload, no install progress
			// 12s after opening means iOS never took the link
			// (prompt suppressed / server not yet accepting when
			// installd first called). Re-open the same link once,
			// internally, instead of failing the whole update and
			// making the user tap Try Again; the server and the
			// signed package are still alive and unchanged.
			let serverIdle: Bool = {
				guard (viewModel?.uploadProgress ?? 0) == 0 else { return false }
				guard let status = viewModel?.status else { return true }
				switch status {
				case .none, .ready: return true
				default: return false
				}
			}()
			if let retryURL, !didRetryOpen, !started, deliveredAt == nil, serverIdle,
			   Date().timeIntervalSince(lastOpenAt) > 12 {
				didRetryOpen = true
				lastOpenAt = Date()
				FileLogger.log("Server update: no install activity after first open, retrying OTA link once", category: "update")
				_ = await UIApplication.shared.open(retryURL)
			}
			if !started && deliveredAt == nil && Date().timeIntervalSince(lastOpenAt) > 40 { return false }
try? await Task.sleep(nanoseconds: 100_000_000)
		}
		// Ten minutes without a delivered payload is a stuck
		// install, not a finished one.
		return false
	}

	/// Terminate the process entirely so the updated copy is what
	/// launches next; iOS finishes the replacement on the home screen.
	@MainActor
	private func _closeForUpdate() {
		// Payload is already with iOS (delivered + grace, or the
		// iDevice install returned), so the Library copies,
		// package, and now-unneeded cached IPA can go before
		// the process closes.
		deleteUpdateFiles()
		if let tag = _activeReleaseTag {
			try? FileManager.default.removeItem(
				at: _preDownloadDirectory.appendingPathComponent("\(tag).ipa"))
			_activeReleaseTag = nil
		}
		UserDefaults.standard.synchronize()
		UIApplication.shared.suspend()
	}

	private func _setInstallProgress(_ value: Double) {
		if installProgress != value { installProgress = value }
	}

	/// Full in-app flow. Returns true when iOS installation was
	/// handed off. Without pairing there is nothing to hand off
	/// to, and the signed copy is not kept in the Library, so
	/// this fails honestly and the files are deleted.
	@MainActor
	private func installLocally(release: SelfUpdateRelease, fallbackCertificate: CertificatePair) async throws -> Bool {
		guard hasPairing else {
			throw NSError(domain: "SelfUpdate", code: -9, userInfo: [NSLocalizedDescriptionKey: String.localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch the update method to Server, then try again.")])
		}
		// Bring the tunnel/connection up while the IPA downloads
		// and signs, instead of only starting it after packaging.
		_connectionTask = Task { try await Self._connectForInstall() }
		defer { _connectionTask = nil }
		let signed = try await prepareSignedUpdate(release: release, fallbackCertificate: fallbackCertificate)
		return try await installSignedViaIDevice(signed)
	}

	@MainActor
	private func prepareSignedUpdate(release: SelfUpdateRelease, fallbackCertificate: CertificatePair) async throws -> Signed {
		// Retry after a signing/install failure lands here with
		// the IPA already downloaded: reuse the validated cache
		// file and go straight to signing/installing again.
		if let downloaded = await _downloadedIPA(for: release) {
			try Task.checkCancellation()
			return try await importAndSign(ipa: downloaded, release: release, fallbackCertificate: fallbackCertificate)
		}

		guard let url = release.downloadURL else {
			throw NSError(domain: "SelfUpdate", code: -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("This release has no downloadable IPA.")])
		}

		phase = .downloading(0)
		let entry = DownloadManager.shared.startExternalDownload(
			id: "selfupdate-\(release.tag)",
			fileName: "Wasmio-\(release.version).ipa",
			totalBytes: release.assetSize,
			pause: { [weak self] in self?._snapshotDownloadTasks().forEach { $0.suspend() } },
			resume: { [weak self] in self?._snapshotDownloadTasks().forEach { $0.resume() } },
			cancel: { [weak self] in self?.endFlow() }
		)
		_downloadEntry = entry
		let ipa: URL
		do {
			let downloaded = try await download(from: url, tag: release.tag, size: release.assetSize)
			// Validate and cache before importing, so even a
			// first-attempt install failure retries from this
			// file instead of downloading it again.
			ipa = try await _storeDownloadedIPA(downloaded, for: release)
		} catch {
			DownloadManager.shared.finishExternalDownload(entry, error: error)
			_downloadEntry = nil
			throw error
		}
		DownloadManager.shared.finishExternalDownload(entry, recordHistory: false)
		_downloadEntry = nil
		try Task.checkCancellation()

		return try await importAndSign(ipa: ipa, release: release, fallbackCertificate: fallbackCertificate)
	}

	@MainActor
	private func importAndSign(ipa: URL, release: SelfUpdateRelease, fallbackCertificate: CertificatePair) async throws -> Signed {
		// Import only as a signing step: the entry is tracked and
		// deleted with the signed copy as soon as the install is
		// handed off or the flow stops. It never stays in the
		// Library.
		phase = .importing
		let imported: AppInfoPresentable
		do {
			imported = try await withCheckedThrowingContinuation { (c: CheckedContinuation<AppInfoPresentable, Error>) in
				FR.handlePackageFile(ipa) { c.resume(with: $0) }
			}
		} catch {
			// Keep the cached IPA for the retry. The one exception:
			// extraction/Payload failure means the cached bytes
			// themselves are the problem (digest is advisory now,
			// so its presence proves nothing), so clear only that
			// corrupt file and let the next attempt download fresh
			// instead of re-importing the same bad file forever.
			if let importError = error as? ImportError,
			   importError.step == .extract || importError.step == .payload {
				try? FileManager.default.removeItem(at: ipa)
				FileLogger.log("Cached update \(release.version) failed extraction and was cleared as corrupt", category: "update")
			}
			throw error
		}
		_importedUpdate = imported
		// Identity guard, before signing options force our
		// bundle ID/version onto whatever was downloaded: the
		// imported IPA must actually BE Wasmio at the
		// release's version. A wrong asset or a corrupt cache
		// is cleared so the retry downloads fresh instead of
		// signing/installing the wrong app over ourselves.
		// Build tags carry no marketing version to match, so
		// only the bundle ID is checked for them.
		var ownIDs: Set<String> = ["io.wasmsign.ios", "ryuk2.anoxclan.com"]
		if let running = Bundle.main.bundleIdentifier {
			ownIDs.insert(running.lowercased())
		}
		let importedID = (imported.identifier ?? imported.originalIdentifier)?.lowercased()
		let importedVersion = imported.version?
			.trimmingCharacters(in: .whitespacesAndNewlines)
		// Exact marketing version; a suffixed staging tag
		// (v6.30-beta) matches its base version (6.30) so a
		// manual prerelease install from All Versions works.
		let baseVersion = release.version.split(separator: "-").first
			.map(String.init) ?? release.version
		let versionMatches = release.isBuild
			|| importedVersion == release.version
			|| importedVersion == baseVersion
		guard let importedID, ownIDs.contains(importedID), versionMatches else {
			try? FileManager.default.removeItem(at: ipa)
			FileLogger.log("Update \(release.version) identity mismatch (found \(importedID ?? "unknown") \(importedVersion ?? "unknown")); cached IPA cleared", category: "update")
			throw NSError(domain: "SelfUpdate", code: -13, userInfo: [NSLocalizedDescriptionKey: "The downloaded update is not Wasmio \(release.version) and was cleared. Try again to download it fresh."])
		}
		// The source IPA stays in the update cache (the import
		// copied it); deleting it here is what forced every
		// install-failure retry to download the update again.
		try Task.checkCancellation()

		// Remembered certificate/settings for RyukSign itself win over
		// the global selection, so the update installs in place.
		let store = LastSigningSettingsStore.shared
		let certificate = Storage.shared.certificate(for: store.certificateUUID(for: imported))
			?? fallbackCertificate
		var options: Options
		if let saved = store.settings(for: imported), saved.enabled {
			options = store.applicableOptions(from: saved)
		} else {
			options = OptionsManager.shared.options
		}
		// Preserve the downloaded copy's own identity: from
		// v6.30 that is io.wasmsign.ios, so an update signed by
		// the legacy ryuk2.anoxclan.com copy installs beside it
		// as the new app (backup in the old copy, restore in
		// the new one) instead of being forced back onto the
		// old bundle ID. Same-identity updates install in place
		// exactly as before.
		options.appIdentifier = importedID
		// Base version only: signing a suffixed version
		// (6.30-beta) into the bundle would make every later
		// semver check fail and disable self-update forever.
		options.appVersion = release.isBuild
			? Bundle.main.version
			: String(release.version.prefix { $0.isNumber || $0 == "." })
		options.escapeScan = false
		options.removeExtensions = false
		// Identity must survive the update or iOS gives the new build a
		// fresh container and the Telegram session (and all app data)
		// appears wiped. FR.signPackageFile enforces this too.
		options.ppqProtection = .disabled
		options.keychainIsolation = false
		options.removeAppGroups = false
		// Self-sign whitelist: nothing remembered for other
		// apps leaks into Wasmio's own bundle.
		options.injectionFiles = []
		options.tweakInjections = nil
		options.mergeEntitlements = false
		options.appEntitlementsFile = nil

		phase = .signing
		let signed = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Signed, Error>) in
			FR.signPackageFile(imported, using: options, icon: nil, certificate: certificate) { result in
				c.resume(with: result)
			}
		}
		_lastSignedUpdate = signed
		store.save(options: options, certificateUUID: certificate.uuid, icon: nil, for: imported)
		try Task.checkCancellation()
		return signed
	}

	@MainActor
	private func installSignedViaIDevice(_ signed: Signed) async throws -> Bool {
		// Throwing, not returning false: the false path left
		// the phase at .signing with no way to retry.
		guard hasPairing else {
			throw NSError(domain: "SelfUpdate", code: -9, userInfo: [NSLocalizedDescriptionKey: String.localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch the update method to Server, then try again.")])
		}
		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: true)
		let progress = viewModel.objectWillChange
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in self?._setInstallProgress(viewModel.overallProgress) }
		defer { progress.cancel() }
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()
		_updatePackage = package

		if let connection = _connectionTask {
			try await connection.value
		} else {
			try await Self._connectForInstall()
		}

		let replacesRunningApp = signed.identifier == Bundle.main.bundleIdentifier
		try await BuiltInTunnel.shared.keepingAwake {
			try await InstallationProxy(viewModel: viewModel).install(at: package, suspend: replacesRunningApp)
		}
		if replacesRunningApp {
			// Installed over ourselves: close completely so the new
			// version is what opens next, not this running copy.
			FileLogger.log("Update installed via iDevice, closing app so the update applies", category: "update")
			_closeForUpdate()
		} else {
			// Different identity (bundle-ID move): the new copy
			// installed beside this one; stay open.
			deleteUpdateFiles()
		}
		return true
	}

	private static func _connectForInstall() async throws {
		if InstallConnection.current == .direct {
			try await InstallConnection.connectDirectly()
		} else if LoopbackVPN.shouldAutoConnect, !(await LoopbackVPN.ensureConnected()) {
			throw NSError(domain: "SelfUpdate", code: -7, userInfo: [NSLocalizedDescriptionKey: LoopbackVPN.notConnectedMessage])
		}
	}

	// MARK: - Download

	private func _resumeFile(tag: String) -> URL {
		_preDownloadDirectory.appendingPathComponent("\(tag).resume")
	}

	/// 4 range chunks on the background session when size is
	/// known (GitHub CDN single-stream is slow in EG). The
	/// first chunk runs alone as a probe (see
	/// _parallelDownload). Falling back to the single resumable
	/// task only happens when little was actually transferred:
	/// after a substantial parallel attempt, a single download
	/// would re-download the whole update in the same run —
	/// the progress-restart the user saw as downloading twice.
	/// That failure surfaces instead, and Try Again restarts
	/// the parallel download (chunk resume data is never
	/// saved, so chunks cannot resume).
	private func download(from url: URL, tag: String, size: Int64) async throws -> URL {
		_downloadLock.lock(); _activeDownloadTag = tag; _downloadLock.unlock()
		defer {
			_downloadLock.lock()
			if _activeDownloadTag == tag { _activeDownloadTag = nil }
			_downloadLock.unlock()
		}
		if size > 20_000_000 {
			do { return try await _parallelDownload(from: url, tag: tag, size: size) }
			catch is CancellationError { throw CancellationError() }
			catch {
				if Task.isCancelled || (error as? URLError)?.code == .cancelled {
					throw CancellationError()
				}
				_downloadLock.lock()
				let transferred = _parallelBytesTransferred
				_downloadLock.unlock()
				// "Little": under an eighth of the asset (half
				// a chunk), retries included — e.g. Range
				// rejected up front. Anything more and the
				// fallback costs a second full download.
				guard transferred < size / 8 else {
					FileLogger.log("Parallel update download failed after \(transferred) of \(size) bytes; not re-downloading as a single task: \(Self.describe(error))", category: "update")
					throw error
				}
				FileLogger.log("Parallel update download fell back after \(transferred) of \(size) bytes: \(Self.describe(error))", category: "update")
			}
		}
		try Task.checkCancellation()
		return try await _singleDownload(from: url, tag: tag)
	}

	/// One range chunk, retried once before failing. A body
	/// the exact size of the whole asset means Range was not
	/// honoured and the server sent the complete IPA: that
	/// file is returned as the finished download instead of
	/// being thrown away for a second, single download. A
	/// wrong size larger than the chunk (but not the whole
	/// asset) is deterministic, so it is not retried — the
	/// retry would only download the same wrong body again.
	private func _downloadChunk(
		from url: URL, tag: String, index: Int,
		start: Int64, end: Int64, fullSize: Int64
	) async throws -> (file: URL, isFullFile: Bool) {
		let expected = end - start + 1
		for attempt in 0..<2 {
			try Task.checkCancellation()
			let file: URL
			do {
				var req = URLRequest(url: url)
				req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
				file = try await _taskDownload(request: req, description: "\(tag)|\(index)")
			} catch {
				if Task.isCancelled { throw CancellationError() }
				if (error as? URLError)?.code == .cancelled || attempt == 1 {
					throw error
				}
				FileLogger.log("Update chunk \(index) failed, retrying once: \(Self.describe(error))", category: "update")
				continue
			}
			let got = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? -1
			if got == expected { return (file, false) }
			if got == fullSize {
				FileLogger.log("Update chunk \(index) returned the whole \(fullSize)-byte IPA (Range not honoured); using it as the complete download", category: "update")
				return (file, true)
			}
			try? FileManager.default.removeItem(at: file)
			let mismatch = NSError(domain: "SelfUpdate", code: -11, userInfo: [NSLocalizedDescriptionKey: "Range not honoured"])
			if got > expected || attempt == 1 { throw mismatch }
			FileLogger.log("Update chunk \(index) returned \(got) of \(expected) bytes, retrying once", category: "update")
		}
		throw CancellationError() // unreachable: both attempts return or throw
	}

	private func _parallelDownload(from url: URL, tag: String, size: Int64) async throws -> URL {
		let chunks = 4
		let partSize = (size + Int64(chunks) - 1) / Int64(chunks)
		_downloadLock.lock(); _chunkBytes = [:]; _chunkTotal = size; _reportedProgressStep = -1; _parallelBytesTransferred = 0; _downloadLock.unlock()
		// Probe with the first chunk alone. Launching all 4 at
		// once meant a server ignoring Range sent the whole
		// IPA 4 times, every chunk failed the size check, and
		// the single-download fallback downloaded it a 5th
		// time. Alone, a full-size first chunk IS the IPA; an
		// exact part proves Range works and the rest launch
		// in parallel.
		let first = try await _downloadChunk(
			from: url, tag: tag, index: 0,
			start: 0, end: min(size - 1, partSize - 1), fullSize: size)
		if first.isFullFile {
			_reportProgress(1)
			return first.file
		}
		do {
			// A remaining chunk returning the whole IPA is
			// likewise used as the complete download: cancel
			// its siblings and drop the parts, never throw a
			// finished IPA away. Sibling cancellation errors
			// after that point are expected, not failures.
			let rest: (full: URL?, parts: [URL]) = try await withThrowingTaskGroup(of: (Int, URL, Bool).self) { group in
				for i in 1..<chunks {
					let start = Int64(i) * partSize
					let end = min(size - 1, start + partSize - 1)
					group.addTask { [weak self] in
						guard let self else { throw CancellationError() }
						let chunk = try await self._downloadChunk(
							from: url, tag: tag, index: i,
							start: start, end: end, fullSize: size)
						return (i, chunk.file, chunk.isFullFile)
					}
				}
				var out: [(Int, URL, Bool)] = []
				do {
					for try await part in group {
						out.append(part)
						if part.2 { group.cancelAll() }
					}
				} catch {
					if let full = out.first(where: { $0.2 }) {
						for part in out where part.1 != full.1 {
							try? FileManager.default.removeItem(at: part.1)
						}
						return (full.1, [])
					}
					for part in out { try? FileManager.default.removeItem(at: part.1) }
					throw error
				}
				if let full = out.first(where: { $0.2 }) {
					for part in out where part.1 != full.1 {
						try? FileManager.default.removeItem(at: part.1)
					}
					return (full.1, [])
				}
				return (nil, out.sorted { $0.0 < $1.0 }.map(\.1))
			}
			if let full = rest.full {
				try? FileManager.default.removeItem(at: first.file)
				_reportProgress(1)
				return full
			}
			let parts = [first.file] + rest.parts
			let dest = FileManager.default.temporaryDirectory.appendingPathComponent("SelfUpdate-\(tag).ipa")
			try? FileManager.default.removeItem(at: dest)
			FileManager.default.createFile(atPath: dest.path, contents: nil)
			do {
				let handle = try FileHandle(forWritingTo: dest)
				defer { try? handle.close() }
				for part in parts {
					let data = try Data(contentsOf: part, options: .mappedIfSafe)
					try handle.write(contentsOf: data)
					try? FileManager.default.removeItem(at: part)
				}
			} catch {
				for part in parts { try? FileManager.default.removeItem(at: part) }
				try? FileManager.default.removeItem(at: dest)
				throw error
			}
			_reportProgress(1)
			return dest
		} catch {
			try? FileManager.default.removeItem(at: first.file)
			throw error
		}
	}

	private func _singleDownload(from url: URL, tag: String) async throws -> URL {
		_downloadLock.lock(); _chunkBytes = [:]; _chunkTotal = 0; _reportedProgressStep = -1; _downloadLock.unlock()
		if let data = try? Data(contentsOf: _resumeFile(tag: tag)), !data.isEmpty {
			// Consume it: bad resume data that fails without
			// producing fresh data was retried forever. The
			// delegate writes a new file if this attempt
			// pauses/cancels with resume data again.
			try? FileManager.default.removeItem(at: _resumeFile(tag: tag))
			let task = _session.downloadTask(withResumeData: data)
			task.taskDescription = tag
			return try await _awaitTask(task)
		}
		var req = URLRequest(url: url)
		req.cachePolicy = .reloadIgnoringLocalCacheData
		return try await _taskDownload(request: req, description: tag)
	}

	private func _taskDownload(request: URLRequest, description: String) async throws -> URL {
		// Reattach to a still-running background task (relaunch /
		// pre-download already in flight) instead of duplicating.
		let existing = await _session.allTasks.compactMap { $0 as? URLSessionDownloadTask }
			.first { $0.taskDescription == description && $0.state == .running }
		if let existing { return try await _awaitTask(existing) }
		let task = _session.downloadTask(with: request)
		task.taskDescription = description
		task.priority = URLSessionTask.highPriority
		return try await _awaitTask(task)
	}

	private func _snapshotDownloadTasks() -> [URLSessionDownloadTask] {
		_downloadLock.lock()
		defer { _downloadLock.unlock() }
		return _downloadTasks
	}

	private func _awaitTask(_ task: URLSessionDownloadTask) async throws -> URL {
		_downloadLock.lock()
		_downloadTasks.append(task)
		_downloadLock.unlock()
		defer {
			_downloadLock.lock()
			_downloadTasks.removeAll { $0.taskIdentifier == task.taskIdentifier }
			_downloadLock.unlock()
		}
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				_downloadLock.lock()
				if let completed = _completedDownloads.removeValue(forKey: task.taskIdentifier) {
					_downloadLock.unlock()
					continuation.resume(with: completed)
					return
				}
				_continuations[task.taskIdentifier] = continuation
				_downloadLock.unlock()
				task.resume()
			}
		} onCancel: {
			task.cancel(byProducingResumeData: { [weak self] data in
				// Chunk tasks (description "tag|index") must not save
				// resume data: it would overwrite the whole-file resume
				// file and later resume a chunk as if it were the IPA.
				guard let self, let data, let tag = task.taskDescription, !tag.contains("|") else { return }
				try? FileManager.default.createDirectory(at: self._preDownloadDirectory, withIntermediateDirectories: true)
				try? data.write(to: self._resumeFile(tag: tag))
			})
		}
	}

	private func _reportProgress(_ progress: Double) {
		// A chunk returning the whole IPA can push the summed
		// chunk bytes past the asset size; the card never
		// shows more than 100%.
		let progress = min(1, max(0, progress))
		// didWriteData fires per chunk on the session queue;
		// spawning a MainActor task and publishing
		// preDownloadProgress for every chunk kept the main
		// thread busy for the whole download. Half-percent
		// steps are all the UI can show.
		let step = min(200, Int(progress * 200))
		_downloadLock.lock()
		let passes = progress >= 1 || step != _reportedProgressStep
		if passes { _reportedProgressStep = step }
		_downloadLock.unlock()
		guard passes else { return }

		Task { @MainActor in
			self.preDownloadProgress = progress
			guard case .downloading(let current) = self.phase else { return }
			if progress >= 1 || Int(progress * 100) != Int(current * 100) {
				self.phase = .downloading(progress)
			}
		}
	}
}

extension SelfUpdateManager: URLSessionDownloadDelegate {
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
					didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		_downloadLock.lock()
		// Only the download() call in flight reports progress:
		// a stale or cancelled task (e.g. a superseded
		// pre-download) must not inflate this attempt's bytes.
		guard let activeTag = _activeDownloadTag,
		      let description = downloadTask.taskDescription,
		      description == activeTag || description.hasPrefix(activeTag + "|")
		else { _downloadLock.unlock(); return }
		_chunkBytes[description] = totalBytesWritten
		_parallelBytesTransferred += bytesWritten
		let total = _chunkTotal
		let written = total > 0
			? min(total, _chunkBytes.values.reduce(0, +))
			: _chunkBytes.values.reduce(0, +)
		_downloadLock.unlock()
		if total > 0 {
			_reportProgress(Double(written) / Double(total))
			if let entry = _downloadEntry {
				DownloadManager.shared.updateExternalProgress(entry, bytesDownloaded: written, totalBytes: total)
			}
		} else if totalBytesExpectedToWrite > 0 {
			_reportProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
			if let entry = _downloadEntry {
				DownloadManager.shared.updateExternalProgress(entry, bytesDownloaded: totalBytesWritten, totalBytes: totalBytesExpectedToWrite)
			}
		}
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		let dest = FileManager.default.temporaryDirectory
			.appendingPathComponent("SelfUpdate-\(downloadTask.taskIdentifier).ipa")
		try? FileManager.default.removeItem(at: dest)
		let result: Result<URL, Error>
		do {
			try FileManager.default.moveItem(at: location, to: dest)
			if let tag = downloadTask.taskDescription, !tag.contains("|") {
				try? FileManager.default.removeItem(at: _resumeFile(tag: tag))
			}
			result = .success(dest)
		} catch {
			result = .failure(error)
		}
		_deliver(result, for: downloadTask.taskIdentifier)
	}

	/// Resume the waiter, or cache the result for a waiter
	/// that has not stored its continuation yet.
	private func _deliver(_ result: Result<URL, Error>, for taskIdentifier: Int) {
		_downloadLock.lock()
		let continuation = _continuations.removeValue(forKey: taskIdentifier)
		if continuation == nil {
			if _completedDownloads.count >= 32 { _completedDownloads.removeAll() }
			_completedDownloads[taskIdentifier] = result
		}
		_downloadLock.unlock()
		continuation?.resume(with: result)
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard let error else { return }
		if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
		   let tag = task.taskDescription, !tag.contains("|") {
			try? FileManager.default.createDirectory(at: _preDownloadDirectory, withIntermediateDirectories: true)
			try? data.write(to: _resumeFile(tag: tag))
		}
		_deliver(.failure(error), for: task.taskIdentifier)
	}

	func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
		DispatchQueue.main.async { [weak self] in
			self?.backgroundCompletionHandler?()
			self?.backgroundCompletionHandler = nil
		}
	}
}

private extension Data {
	mutating func append(_ string: String) {
		append(Data(string.utf8))
	}
}
