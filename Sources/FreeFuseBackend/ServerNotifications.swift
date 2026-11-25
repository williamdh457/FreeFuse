import Foundation
import GRDB
import MediaSources

/// Push-driven library refresh (Plex websocket). Changes are debounced, mapped to the affected libraries
/// through `server_binding`, and applied with a library-scoped sync. Reconnects with capped exponential
/// backoff (our own policy: 2 s doubling to 5 min, reset after a healthy connection).
extension FreeFuseBackend {
    static let notificationDebounce: Duration = .seconds(3)

    /// Starts listeners for indexed servers that push changes and stops listeners for removed ones.
    public func refreshServerNotifications() async {
        guard notificationsEnabled else { return }
        var wanted = Set<UUID>()
        for config in await registry.configurations
            where config.includedInLibrary && config.kind.isMediaServer && !changingSourceProxies.contains(config.id) {
            guard (try? await registry.source(id: config.id)) is any ServerChangeNotifying else { continue }
            wanted.insert(config.id)
            if notificationListeners[config.id] == nil {
                let id = config.id
                notificationListeners[id] = Task { [weak self] in await self?.listen(connectionID: id) }
            }
        }
        for (id, task) in notificationListeners where !wanted.contains(id) { task.cancel(); notificationListeners[id] = nil }
    }

    private func listen(connectionID: UUID) async {
        var delay: Duration = .seconds(2)
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                guard let source = try await registry.source(id: connectionID) as? any ServerChangeNotifying else { return }
                let stream = try await source.changeNotifications()
                var pending = ServerChange()
                var flushAt: ContinuousClock.Instant?
                // Collect changes until the stream is quiet for the debounce window, then apply.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    let (ticks, tick) = AsyncStream.makeStream(of: ServerChange?.self)
                    group.addTask {
                        do { for try await change in stream { tick.yield(change) } } catch { tick.finish(); throw error }
                        tick.finish()
                    }
                    group.addTask {
                        while !Task.isCancelled { try await Task.sleep(for: .milliseconds(500)); tick.yield(nil) }
                    }
                    for await event in ticks {
                        if let change = event { pending.formUnion(change); flushAt = .now + Self.notificationDebounce; delay = .seconds(2) }
                        else if let at = flushAt, ContinuousClock.now >= at {
                            let batch = pending; pending = ServerChange(); flushAt = nil
                            await applyServerChange(connectionID: connectionID, batch)
                        }
                    }
                    group.cancelAll()
                    if !pending.isEmpty { await applyServerChange(connectionID: connectionID, pending) }
                }
            } catch is CancellationError { return }
            catch {}
            if Task.isCancelled { return }
            if ContinuousClock.now - started > .seconds(60) { delay = .seconds(2) }
            do { try await Task.sleep(for: delay) } catch { return }
            delay = min(delay * 2, .seconds(300))
        }
    }

    /// Library-scoped resync for a batch of server changes.
    func applyServerChange(connectionID: UUID, _ change: ServerChange) async {
        guard !change.isEmpty, !changingSourceProxies.contains(connectionID),
              !(availabilityState[connectionID]?.isOffline ?? false) else { return }
        _ = try? await scan(connectionID: connectionID, libraryIDs: try? await affectedLibraries(connectionID: connectionID, change))
    }

    /// nil = unknown item without a section: sync every library.
    func affectedLibraries(connectionID: UUID, _ change: ServerChange) async throws -> Set<String>? {
        var libraries = change.libraryIDs
        let ids = Array(change.itemIDs)
        let known = try await database.reader.read { db -> Set<String> in
            guard !ids.isEmpty else { return [] }
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return Set(try String.fetchAll(db, sql: "SELECT DISTINCT itemID || char(31) || libraryID FROM server_binding WHERE connectionID = ? AND itemID IN (\(marks))",
                                           arguments: StatementArguments([connectionID.uuidString] + ids)))
        }
        var matched = Set<String>()
        for pair in known {
            let parts = pair.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            matched.insert(String(parts[0])); libraries.insert(String(parts[1]))
        }
        // New items carry their section in timeline entries; an unknown id with no section means "look everywhere".
        if !change.itemIDs.subtracting(matched).isEmpty && change.libraryIDs.isEmpty { return nil }
        return libraries
    }
}
