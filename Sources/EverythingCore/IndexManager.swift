import Foundation

/// Coordinates background indexing, binary cache loading/saving, and live `FSEventsMonitor` updates.
public final class IndexManager {
    private let stateLock = NSLock()
    private var _arena = CompactFileArena()
    private var _configuration: IndexConfiguration
    private var _isIndexing = false

    private let indexer = FileIndexer()
    private let workQueue = DispatchQueue(label: "com.everythingmac.indexmanager", qos: .userInitiated)
    private var activeCancellation: FileIndexer.CancellationToken?
    private var fsMonitor: FSEventsMonitor?
    private var pendingSaveWorkItem: DispatchWorkItem?

    public var onArenaUpdated: ((CompactFileArena) -> Void)?
    public var onIndexingStateChanged: ((Bool, Int) -> Void)?

    public var arena: CompactFileArena {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _arena
    }

    public var configuration: IndexConfiguration {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _configuration
    }

    public var isIndexing: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isIndexing
    }

    public init(configuration: IndexConfiguration = IndexConfiguration.load()) {
        self._configuration = configuration
    }

    /// Starts the index lifecycle: loads disk cache immediately if valid, otherwise performs initial build,
    /// then attaches real-time `FSEventsMonitor`.
    public func start() {
        let cfg = configuration
        workQueue.async { [weak self] in
            guard let self = self else { return }
            if let cached = IndexPersistence.load(expectedFingerprint: cfg.fingerprint) {
                self.setArena(cached)
                self.startMonitoring(configuration: cfg, sinceEventId: cached.stats.lastEventId)
            } else {
                self.performFullIndex(configuration: cfg)
            }
        }
    }

    public func rebuildIndex() {
        let cfg = configuration
        activeCancellation?.cancel()
        workQueue.async { [weak self] in
            self?.performFullIndex(configuration: cfg)
        }
    }

    public func updateConfiguration(_ newConfig: IndexConfiguration) {
        let oldFingerprint: UInt64
        stateLock.lock()
        oldFingerprint = _configuration.fingerprint
        _configuration = newConfig
        stateLock.unlock()

        try? newConfig.save()

        if newConfig.fingerprint != oldFingerprint {
            rebuildIndex()
        }
    }

    public func flushCacheSynchronously() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        let current = arena
        let fp = configuration.fingerprint
        if current.activeCount > 0 {
            try? IndexPersistence.save(arena: current, configFingerprint: fp)
        }
    }

    public func shutdown() {
        activeCancellation?.cancel()
        fsMonitor?.stop()
        fsMonitor = nil
        flushCacheSynchronously()
    }

    // MARK: - Internal Operations

    private func performFullIndex(configuration cfg: IndexConfiguration) {
        fsMonitor?.stop()
        let token = FileIndexer.CancellationToken()
        stateLock.lock()
        activeCancellation = token
        _isIndexing = true
        stateLock.unlock()

        notifyIndexingState(true, count: 0)

        let built = indexer.buildIndex(configuration: cfg, cancellation: token) { [weak self] count in
            self?.notifyIndexingState(true, count: count)
        }

        if token.isCancelled {
            return
        }

        stateLock.lock()
        _arena = built
        _isIndexing = false
        stateLock.unlock()

        notifyIndexingState(false, count: built.activeCount)
        notifyArena(built)

        try? IndexPersistence.save(arena: built, configFingerprint: cfg.fingerprint)
        startMonitoring(configuration: cfg, sinceEventId: built.stats.lastEventId)
    }

    private func startMonitoring(configuration cfg: IndexConfiguration, sinceEventId: UInt64) {
        fsMonitor?.stop()
        let monitor = FSEventsMonitor(debounceInterval: 0.35) { [weak self] dirtyDirs, fullRescan, latestEventId in
            guard let self = self else { return }
            if fullRescan {
                self.rebuildIndex()
                return
            }
            self.workQueue.async { [weak self] in
                guard let self = self, !self.isIndexing else { return }
                var didMutate = false
                let updated = self.indexer.applyIncrementalUpdate(
                    changedDirPaths: dirtyDirs,
                    latestEventId: latestEventId,
                    to: self.arena,
                    configuration: self.configuration,
                    didMutate: &didMutate
                )
                if didMutate {
                    self.setArena(updated)
                    self.scheduleDeferredCacheSave()
                } else {
                    self.stateLock.lock()
                    self._arena = updated
                    self.stateLock.unlock()
                }
            }
        }
        monitor.start(paths: cfg.rootPaths, sinceEventId: sinceEventId)
        fsMonitor = monitor
    }

    private func scheduleDeferredCacheSave() {
        pendingSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isIndexing else { return }
            var snapshot = self.arena
            if snapshot.deletedCount > 0 {
                snapshot = FileIndexer.compactArena(snapshot)
                self.setArena(snapshot)
            }
            try? IndexPersistence.save(arena: snapshot, configFingerprint: self.configuration.fingerprint)
        }
        pendingSaveWorkItem = item
        workQueue.asyncAfter(deadline: .now() + 90.0, execute: item)
    }

    private func setArena(_ newArena: CompactFileArena) {
        stateLock.lock()
        _arena = newArena
        stateLock.unlock()
        notifyArena(newArena)
    }

    private func notifyArena(_ snapshot: CompactFileArena) {
        if let cb = onArenaUpdated {
            DispatchQueue.main.async {
                cb(snapshot)
            }
        }
    }

    private func notifyIndexingState(_ indexing: Bool, count: Int) {
        if let cb = onIndexingStateChanged {
            DispatchQueue.main.async {
                cb(indexing, count)
            }
        }
    }
}
