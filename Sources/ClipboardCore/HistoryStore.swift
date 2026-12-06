import CryptoKit
import Foundation
import Observation
import os

@MainActor
@Observable
public final class HistoryStore {
    /// A panel tab: the whole history or one tag.
    public enum Scope: Hashable, Sendable {
        case history
        case tag(UUID)
    }

    private nonisolated static let logger = Logger(subsystem: Config.bundleID, category: "HistoryStore")
    /// How far after the last known stamp a change is dated when this clock is behind it (`stamp(after:)`).
    private static let stampStep: TimeInterval = 0.001

    /// Newest first.
    public private(set) var items: [ClipItem] = [] {
        didSet {
            lastSearch = nil
        }
    }
    /// Creation order (the order of the panel tabs).
    public private(set) var tags: [Tag] = [] {
        didSet {
            lastSearch = nil
        }
    }
    /// Connected to `SyncService.record`, which decides what to keep: the deletions other Macs must apply. One call
    /// per store operation with all its deletions, and none when there are none: `SyncService` saves its file once
    /// per call, so a call per item would rewrite it once per item on the main thread. Deletions made before one is
    /// connected (what expired while the app was not running, dropped by `init`) are handed over when it is.
    public var deletionRecorder: (@MainActor ([SyncDeletion]) -> Void)? {
        didSet {
            let pending = pendingDeletions
            pendingDeletions = []
            recordDeletions(pending)
        }
    }
    /// The latest deletion of a content hash this Mac knows of, its own or another Mac's
    /// (`SyncService.latestDeletion(ofItem:)`): a new copy of that content is dated after it (`stamp(after:)`).
    public var knownDeletion: (@MainActor (String) -> Date?)?
    /// Content hashes copied as concealed in this session, with the date of the capture. In memory only, never saved,
    /// and kept after the concealed item expires: a plain copy another Mac lists is deleted from that date once this
    /// Mac sees it (`SyncService.sync`), however late its file arrives. Recording that at the capture instead would
    /// publish the hash of a secret no other Mac had.
    public private(set) var concealedCaptures: [String: Date] = [:]
    /// How long a concealed item is kept, from its capture. For the ones added from now on: an item keeps the
    /// expiry it was given.
    public var concealedLifetime = Config.concealedLifetime
    /// Called after every save; the app uses it to publish to other Macs shortly after a local change.
    public var onPersist: (@MainActor () -> Void)?

    private let persistence: HistoryPersistence
    private let now: () -> Date
    /// Deletions made while no `deletionRecorder` is connected.
    private var pendingDeletions: [SyncDeletion] = []
    /// The last search and its results (`search`), dropped whenever the items or tags change. Not observed: it is
    /// written while the panel reads the results.
    @ObservationIgnored private var lastSearch: (query: String, scope: Scope, results: [ClipItem])?
    /// Searches actually run, for the tests.
    @ObservationIgnored private(set) var searchCount = 0

    public init(persistence: HistoryPersistence, now: @escaping () -> Date = Date.init) {
        self.persistence = persistence
        self.now = now
        items = persistence.load()
        tags = persistence.loadTags()
        let recreatedTags = persistence.tagsWereLost && recreateLostTags()
        let untaggedOrphans = untagOrphans()
        if prune() || untaggedOrphans || recreatedTags {
            persist()
        }
    }

    // MARK: capture

    /// Content within the limits, with its hash: what `add` needs that can be worked out off the main thread.
    public struct PreparedContent: Sendable {
        let content: ClipContent
        let hash: String
    }

    /// Checks the limits and hashes the content (seconds for a large image), on any thread. Nil when over the limits.
    public nonisolated static func prepare(_ content: ClipContent) -> PreparedContent? {
        // Checked before hashing, so a huge copy costs nothing; only the size is logged, never the content.
        switch content {
        case .text(let text):
            guard text.utf8.count <= Config.maxTextBytes else {
                logger.notice("Dropping text of \(text.utf8.count, privacy: .public) bytes, over the limit")
                return nil
            }
        case .image(let data):
            guard data.count <= Config.maxImageBytes else {
                logger.notice("Dropping image of \(data.count, privacy: .public) bytes, over the limit")
                return nil
            }
        }
        return PreparedContent(content: content, hash: hash(of: content))
    }

    @discardableResult
    public func add(_ content: ClipContent, source: SourceApp, concealed: Bool) -> ClipItem? {
        guard let prepared = Self.prepare(content) else {
            return nil
        }
        return add(prepared, source: source, concealed: concealed)
    }

    @discardableResult
    public func add(_ prepared: PreparedContent, source: SourceApp, concealed: Bool) -> ClipItem? {
        let content = prepared.content
        let hash = prepared.hash
        let previous = items.first { $0.contentHash == hash }
        // A plain copy is dated after the previous copy and after any deletion of the same content this Mac knows of,
        // so it survives them in the merge. A concealed one keeps this clock's time: it never leaves the Mac and
        // `expiresAt` counts from it.
        let createdAt = concealed
            ? now()
            : stamp(after: [previous?.createdAt, knownDeletion?(hash)].compactMap { $0 }.max())
        let expiresAt: Date? = concealed
            ? createdAt.addingTimeInterval(concealedLifetime)
            : nil
        // What Universal Clipboard hands over does not say the app it was copied in, so a card that has one keeps
        // it; the sync merge does the same, so the rule is one with and without sync.
        let keepsPreviousSource = !concealed && previous?.isConcealed == false
            && PasteboardClassifier.isUniversalClipboard(bundleID: source.bundleID, name: source.name)
        let itemSource = keepsPreviousSource
            ? SourceApp(bundleID: previous?.sourceAppBundleID, name: previous?.sourceAppName)
            : source
        var item: ClipItem

        switch content {
        case .text(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            item = ClipItem(
                createdAt: createdAt, kind: .text, text: text, imageFileName: nil,
                contentHash: hash, source: itemSource, isConcealed: concealed, expiresAt: expiresAt
            )
        case .image(let data) where concealed:
            item = ClipItem(
                createdAt: createdAt, kind: .image, text: nil, imageFileName: nil, inMemoryImage: data,
                contentHash: hash, source: itemSource, isConcealed: true, expiresAt: expiresAt
            )
        case .image(let data):
            let fileName = "\(hash).png"
            do {
                try persistence.writeImage(data, named: fileName)
            } catch {
                Self.logger.error("Dropping image, cannot write it: \(error.localizedDescription, privacy: .public)")
                return nil
            }
            item = ClipItem(
                createdAt: createdAt, kind: .image, text: nil, imageFileName: fileName,
                contentHash: hash, source: itemSource, isConcealed: false, expiresAt: nil
            )
        }

        // A re-copy keeps the tag and the name, and when they were set, so other Macs do not take them for a newer
        // change. A concealed re-copy drops them (concealed items are never tagged nor named); for a saved value it
        // is also a deletion other Macs must apply, so the value does not stay there as plain text.
        var deletions: [SyncDeletion] = []
        if !item.isConcealed {
            if let previous {
                keepOrder(ofTagOf: previous)
            }
            item.tagID = previous?.tagID
            item.tagChangedAt = previous?.tagChangedAt
            item.customName = previous?.customName
            item.customNameChangedAt = previous?.customNameChangedAt
        } else {
            let plainPrevious = previous.flatMap { previous in
                previous.isConcealed
                    ? nil
                    : SyncItem(previous).lastChange
            }
            let capturedAt = stamp(after: [plainPrevious, knownDeletion?(hash)].compactMap { $0 }.max())
            concealedCaptures[hash] = capturedAt
            if plainPrevious != nil {
                deletions = [.item(hash, at: capturedAt)]
            }
        }
        items.removeAll { $0.contentHash == hash }
        items.insert(item, at: 0)
        prune(handingOver: deletions)
        persist()
        return item
    }

    public func promote(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return
        }
        keepOrder(ofTagOf: items[index])
        var item = items.remove(at: index)
        item.createdAt = stamp(after: item.createdAt)
        items.insert(item, at: 0)
        persist()
    }

    public func remove(id: UUID) {
        if let item = items.first(where: { $0.id == id }), !item.isConcealed {
            recordDeletions([.item(item.contentHash, at: stamp(after: SyncItem(item).lastChange))])
        }
        items.removeAll { $0.id == id }
        persist()
    }

    /// Names an item; a blank `name` takes its name away, and the card shows the app it was copied from again.
    /// Returns false for an unknown item or a concealed one.
    @discardableResult
    public func renameItem(id: UUID, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].isConcealed else {
            return false
        }
        let newName = trimmed.isEmpty
            ? nil
            : trimmed
        guard newName != items[index].customName else {
            return true
        }
        items[index].customName = newName
        items[index].customNameChangedAt = stamp(after: items[index].customNameChangedAt)
        persist()
        return true
    }

    /// Clears the untagged items; tagged ones are kept.
    public func removeUntagged() {
        recordDeletions(items.filter { $0.tagID == nil && !$0.isConcealed }.map { item in
            .item(item.contentHash, at: stamp(after: SyncItem(item).lastChange))
        })
        items.removeAll { $0.tagID == nil }
        persist()
    }

    public func purgeExpired() {
        if prune() {
            persist()
        }
    }

    // MARK: tags

    @discardableResult
    public func createTag(name: String, colorIndex: Int) -> Tag? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.isValidColor(colorIndex) else {
            return nil
        }
        let tag = Tag(name: trimmed, colorIndex: colorIndex, changedAt: now())
        tags.append(tag)
        persist()
        return tag
    }

    /// `tagID == nil` removes the tag; the item is then treated as just copied.
    /// Returns false for an unknown item, a concealed item or an unknown tag.
    @discardableResult
    public func setTag(itemID: UUID, tagID: UUID?) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == itemID }), !items[index].isConcealed else {
            return false
        }
        if let tagID {
            guard tags.contains(where: { $0.id == tagID }) else {
                return false
            }
            // The tag it has, chosen again (it is the one marked in the menu, and the first of the picker), is
            // still a choice made now, which the other Macs have to hear of; but the item was already in the tag,
            // and keeps its place there. One that comes in goes first.
            if items[index].tagID != tagID {
                takeOut(items[index], ofTheOrderOfTag: items[index].tagID)
                let others = orderedItems(ofTag: tagID).filter { $0.id != itemID }
                setOrder([items[index].contentHash] + others.map(\.contentHash), ofTag: tagID)
            }
            items[index].tagID = tagID
            items[index].tagChangedAt = stamp(after: items[index].tagChangedAt)
        } else if items[index].tagID != nil {
            takeOut(items[index], ofTheOrderOfTag: items[index].tagID)
            untag { $0.id == itemID }
            prune()
        }
        persist()
        return true
    }

    @discardableResult
    public func renameTag(id: UUID, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = tags.firstIndex(where: { $0.id == id }) else {
            return false
        }
        tags[index].name = trimmed
        tags[index].changedAt = stamp(after: tags[index].changedAt)
        persist()
        return true
    }

    @discardableResult
    public func recolorTag(id: UUID, colorIndex: Int) -> Bool {
        guard Self.isValidColor(colorIndex), let index = tags.firstIndex(where: { $0.id == id }) else {
            return false
        }
        tags[index].colorIndex = colorIndex
        tags[index].changedAt = stamp(after: tags[index].changedAt)
        persist()
        return true
    }

    /// Moves an item of a tag to the place another item of that tag has, in the order of the tag: the items between
    /// the two move one place towards where it was. Returns false unless both items have the same tag.
    @discardableResult
    public func moveItem(id: UUID, toPlaceOf targetID: UUID) -> Bool {
        guard let tagID = items.first(where: { $0.id == id })?.tagID else {
            return false
        }
        var ordered = orderedItems(ofTag: tagID)
        guard let from = ordered.firstIndex(where: { $0.id == id }),
              let target = ordered.firstIndex(where: { $0.id == targetID }) else {
            return false
        }
        guard from != target else {
            return true
        }
        ordered.insert(ordered.remove(at: from), at: target)
        setOrder(ordered.map(\.contentHash), ofTag: tagID)
        persist()
        return true
    }

    /// Its items go back to the history as if just copied; none is deleted.
    public func deleteTag(id: UUID) {
        let deletions = tags.first { $0.id == id }.map { [SyncDeletion.tag(id, at: stamp(after: $0.changedAt))] } ?? []
        tags.removeAll { $0.id == id }
        untag { $0.tagID == id }
        prune(handingOver: deletions)
        persist()
    }

    /// Replaces memory with what is on disk (after a restore). In-memory concealed items are dropped. The caller says
    /// which kind of restore this is, because sync reads the stamps differently:
    /// - `markingChanges: true`, a restore the user asked for. What came back counts as changed now, so it wins over
    ///   an older deletion on another Mac, even when sync is turned on only later; what is gone counts as deleted.
    ///   `createdAt` is kept, so the order does not change.
    /// - `markingChanges: false`, the first-launch restore that fills an empty new Mac. Items and tags keep the stamps
    ///   the backup carries and nothing is recorded as deleted (but what expires, as always: `expiryDeletion`), so
    ///   the normal merge rules decide against the other Macs: stamping it as changed now would undo, once sync is
    ///   on, everything they did since that backup.
    /// There is no default: forgetting the choice would silently pick one of the two.
    public func reloadFromDisk(markingChanges: Bool) {
        // With the stamp of the name, which `lastChange` leaves out: the restored name has to be the newest too.
        let previousItems = Dictionary(
            items.filter { !$0.isConcealed }.map { ($0.contentHash, Self.lastStamp(of: $0)) }, uniquingKeysWith: max
        )
        let previousTags = Dictionary(tags.map { ($0.id, $0.changedAt) }, uniquingKeysWith: { first, _ in first })
        let previousOrders = Dictionary(
            tags.map { ($0.id, $0.itemOrderChangedAt) }, uniquingKeysWith: { first, _ in first }
        )
        items = persistence.load()
        tags = persistence.loadTags()
        var deletions: [SyncDeletion] = []
        if markingChanges {
            // Each stamp is later than the restored version, the one it replaces and a known deletion (`stamp(after:)`).
            for index in items.indices {
                let hash = items[index].contentHash
                let known = [Self.lastStamp(of: items[index]), previousItems[hash], knownDeletion?(hash)]
                items[index].tagChangedAt = stamp(after: known.compactMap { $0 }.max())
                // The name that came back, or its absence, wins too.
                items[index].customNameChangedAt = items[index].tagChangedAt
            }
            for index in tags.indices {
                let replaced = previousTags[tags[index].id] ?? nil
                let replacedOrder = previousOrders[tags[index].id] ?? nil
                tags[index].changedAt = stamp(after: [tags[index].changedAt, replaced].compactMap { $0 }.max())
                tags[index].itemOrderChangedAt = stamp(
                    after: [tags[index].itemOrderChangedAt, replacedOrder].compactMap { $0 }.max()
                )
            }
            let restoredHashes = Set(items.map(\.contentHash))
            let restoredTagIDs = Set(tags.map(\.id))
            let goneItems = previousItems.filter { !restoredHashes.contains($0.key) }
                .map { SyncDeletion.item($0.key, at: stamp(after: $0.value)) }
            let goneTags = previousTags.filter { !restoredTagIDs.contains($0.key) }
                .map { SyncDeletion.tag($0.key, at: stamp(after: $0.value)) }
            deletions = goneItems + goneTags
        }
        untagOrphans()
        prune(handingOver: deletions)
        persist()
    }

    // MARK: sync

    /// What this Mac publishes: everything but concealed items, which never leave the Mac.
    public func syncSnapshot() -> (items: [SyncItem], tags: [SyncTag]) {
        (items.filter { !$0.isConcealed }.map(SyncItem.init), tags.map(SyncTag.init))
    }

    /// Content hashes of the concealed items, which win over a synced copy (`SyncMerge.merge`).
    public var concealedHashes: Set<String> {
        Set(items.filter(\.isConcealed).map(\.contentHash))
    }

    /// Replaces the synced part of the store with a merge result. Local concealed items and the local ID of each item
    /// are kept (the panel tracks items by ID). Images of new image items must already be in the local images folder:
    /// `SyncService` copies them first. Saves only when something changed, so a quiet round writes nothing (and does
    /// not make the hourly backup think there are changes). Returns whether anything changed. The result is cut to the
    /// local limits before comparing: concealed items count toward them but not toward the merge's, so the local
    /// prune can drop an item another Mac still lists, and a prune after the comparison would save again every round.
    @discardableResult
    public func applySync(_ result: SyncMerge.Result) -> Bool {
        let localIDs = Dictionary(items.map { ($0.contentHash, $0.id) }, uniquingKeysWith: { first, _ in first })
        let synced = result.items.map { item in
            ClipItem(
                id: localIDs[item.contentHash] ?? UUID(),
                createdAt: item.createdAt, kind: item.kind, text: item.text, imageFileName: item.imageFileName,
                contentHash: item.contentHash,
                source: SourceApp(bundleID: item.sourceAppBundleID, name: item.sourceAppName),
                isConcealed: false, expiresAt: nil, tagID: item.tagID, tagChangedAt: Self.localStamp(item.tagChangedAt),
                customName: item.customName, customNameChangedAt: item.customNameChangedAt
            )
        }
        let newTags = result.tags.map { tag in
            Tag(
                id: tag.id, name: tag.name, colorIndex: tag.colorIndex, changedAt: Self.localStamp(tag.changedAt),
                itemOrder: tag.itemOrder, itemOrderChangedAt: tag.itemOrderChangedAt
            )
        }
        let newItems = Self.pruned((items.filter(\.isConcealed) + synced).sorted(by: Self.isNewer), now: now())
        guard newItems != items || newTags != tags else {
            return false
        }
        // What leaves this Mac by the limits (the merge's, or the local ones just applied) is an expiry like `prune()`'s.
        let keptHashes = Set(newItems.map(\.contentHash))
        let heldHashes = Set(items.filter { !$0.isConcealed }.map(\.contentHash))
        let expired = (result.expired + result.items).filter { item in
            heldHashes.contains(item.contentHash) && !keptHashes.contains(item.contentHash)
        }
        recordDeletions(expired.compactMap(expiryDeletion))
        items = newItems
        tags = newTags
        persist()
        return true
    }

    // MARK: search and images

    /// The panel asks on every body pass and key press, and each search reads every text: the same question is
    /// answered from the last search until the items or tags change. `items` is read either way, so a view showing the
    /// results is still updated when they change.
    public func search(_ query: String, in scope: Scope = .history) -> [ClipItem] {
        let current = items
        if let lastSearch, lastSearch.query == query, lastSearch.scope == scope {
            return lastSearch.results
        }
        let results = runSearch(query, in: scope, over: current)
        lastSearch = (query, scope, results)
        searchCount += 1
        return results
    }

    private func runSearch(_ query: String, in scope: Scope, over items: [ClipItem]) -> [ClipItem] {
        let pool: [ClipItem]
        switch scope {
        case .history:
            pool = items
        case .tag(let tagID):
            let tagged = items.filter { $0.tagID == tagID }
            pool = tags.first { $0.id == tagID }?.ordered(tagged) ?? tagged
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return pool
        }
        // By its name too: it is what the user called it, and all there is to find an image by.
        return pool.filter { item in
            !item.isConcealed
                && [item.text, item.customName].contains { $0?.localizedStandardContains(trimmed) ?? false }
        }
    }

    public func imageData(for item: ClipItem) -> Data? {
        if let data = item.inMemoryImage {
            return data
        }
        return item.imageFileName.flatMap(persistence.readImage(named:))
    }

    // MARK: private

    private static func isValidColor(_ colorIndex: Int) -> Bool {
        (0..<Config.tagColorCount).contains(colorIndex)
    }

    /// Newest first; equal dates by content hash, so the same items always come out in the same order and a quiet
    /// sync round compares equal.
    private static func isNewer(_ lhs: ClipItem, _ rhs: ClipItem) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.contentHash < rhs.contentHash
    }

    /// Local data has one way to say "never stamped": nil. A merge result carries `SyncState.unstamped` instead, and
    /// writing that back would make every round look like a change.
    private static func localStamp(_ date: Date) -> Date? {
        guard date != SyncState.unstamped else {
            return nil
        }
        return date
    }

    /// The stamp of a change made here to something last changed at `last` (a hybrid logical clock): this clock's
    /// time, but always after `last`, which may come from another Mac whose clock is ahead. The merge keeps the later
    /// stamp, so dated by this clock alone the change would lose to the one it replaces (a deletion would not stick,
    /// a rename would be undone) until real time caught up. Only this Mac's own stamps change, never the merge, so
    /// every Mac still ends with the same data. A `last` more than `Config.maxClockSkew` ahead is not followed.
    private func stamp(after last: Date?) -> Date {
        let current = now()
        guard let last, last.timeIntervalSince(current) <= Config.maxClockSkew else {
            return current
        }
        return max(current, last.addingTimeInterval(Self.stampStep))
    }

    /// One call per store operation, and none for an empty list (see `deletionRecorder`).
    private func recordDeletions(_ deletions: [SyncDeletion]) {
        guard !deletions.isEmpty else {
            return
        }
        guard let deletionRecorder else {
            pendingDeletions += deletions
            return
        }
        deletionRecorder(deletions)
    }

    /// The deletion other Macs must apply for an item this Mac let expire (`Config.maxAge`, `Config.maxItems`), if
    /// any. Without it, an older tagged version on a Mac that stopped publishing comes back (tagged items never
    /// expire) and undoes the untag that let the item expire. Dated just after its tag change, never at the expiry:
    /// only versions no newer than this Mac's lose, so a re-tag made elsewhere later, even on a Mac that was offline,
    /// still wins. None for an item never tagged (an older untagged copy elsewhere is cut by the same limits), so the
    /// deletions do not list every expiry, nor for one already covered by a known deletion or past the retention.
    private func expiryDeletion(of item: SyncItem) -> SyncDeletion? {
        guard item.tagChangedAt != SyncState.unstamped else {
            return nil
        }
        let deletedAt = item.tagChangedAt.addingTimeInterval(Self.stampStep)
        guard now().timeIntervalSince(deletedAt) <= Config.syncRetention else {
            return nil
        }
        if let known = knownDeletion?(item.contentHash), known >= deletedAt {
            return nil
        }
        return .item(item.contentHash, at: deletedAt)
    }

    /// The items of a tag as it shows them.
    private func orderedItems(ofTag tagID: UUID) -> [ClipItem] {
        let tagged = items.filter { $0.tagID == tagID }
        return tags.first { $0.id == tagID }?.ordered(tagged) ?? tagged
    }

    /// Gives a tag the order of its items, stamped for the other Macs; nothing when it is the one it has.
    private func setOrder(_ contentHashes: [String], ofTag tagID: UUID) {
        guard let index = tags.firstIndex(where: { $0.id == tagID }), tags[index].itemOrder != contentHashes else {
            return
        }
        tags[index].itemOrder = contentHashes
        tags[index].itemOrderChangedAt = stamp(after: tags[index].itemOrderChangedAt)
    }

    /// Before `item` is dated now, which puts it first in the history: its tag keeps showing it where it is. The
    /// order of the tag is by date until it is written down, and an item it does not list goes by its date too, so
    /// the order on show is written down first.
    private func keepOrder(ofTagOf item: ClipItem) {
        guard let tagID = item.tagID, let tag = tags.first(where: { $0.id == tagID }),
              !(tag.itemOrder?.contains(item.contentHash) ?? false) else {
            return
        }
        setOrder(orderedItems(ofTag: tagID).map(\.contentHash), ofTag: tagID)
    }

    /// An item that leaves a tag leaves its order: listed there still, it would go back to its old place, and not
    /// first, when a Mac that knows nothing of the order gives it the tag again.
    private func takeOut(_ item: ClipItem, ofTheOrderOfTag tagID: UUID?) {
        guard let tagID, let order = tags.first(where: { $0.id == tagID })?.itemOrder,
              order.contains(item.contentHash) else {
            return
        }
        setOrder(order.filter { $0 != item.contentHash }, ofTag: tagID)
    }

    /// The latest stamp an item carries, the one of its name included.
    private static func lastStamp(of item: ClipItem) -> Date {
        max(SyncItem(item).lastChange, item.customNameChangedAt ?? SyncState.unstamped)
    }

    /// Clears the tag of every matching item; they become "just copied" and move to the front. A user action stamps
    /// the change, so it wins over older versions on other Macs; `stampingTagChange: false` leaves the stamp as it was.
    private func untag(stampingTagChange: Bool = true, where shouldUntag: (ClipItem) -> Bool) {
        let current = now()
        let moved = items.filter(shouldUntag).map { item in
            var untagged = item
            untagged.tagID = nil
            untagged.createdAt = current
            if stampingTagChange {
                untagged.createdAt = stamp(after: SyncItem(item).lastChange)
                untagged.tagChangedAt = untagged.createdAt
            }
            return untagged
        }
        items.removeAll(where: shouldUntag)
        items.insert(contentsOf: moved, at: 0)
    }

    /// After a tags file that could not be read nor recovered, a stand-in tag for each tag the items point to, so
    /// they stay tagged (on disk too) until a repaired file or another Mac brings the real one back. Each name is
    /// unique, so the merge never fuses two of them (`SyncMerge.fusingSameNames`), and the stamp is older than
    /// `SyncState.unstamped`, so any real version of the tag, even one never stamped, wins over it.
    private func recreateLostTags() -> Bool {
        let known = Set(tags.map(\.id))
        var lostIDs: [UUID] = []
        for tagID in items.compactMap(\.tagID) where !known.contains(tagID) && !lostIDs.contains(tagID) {
            lostIDs.append(tagID)
        }
        let stamp = SyncState.unstamped.addingTimeInterval(-1)
        tags += lostIDs.map { Tag(id: $0, name: "Recovered \($0.uuidString.prefix(8))", colorIndex: 0, changedAt: stamp) }
        return !lostIDs.isEmpty
    }

    /// Items whose tag no longer exists (e.g. the tags file is gone; an unreadable one goes to `recreateLostTags`)
    /// are treated as just copied, so they are not purged by the 30-day rule at launch. Their `tagChangedAt` is kept: a missing tag file is not a
    /// user decision, so it must not win over the other Macs' tagged version, and on a tie the merge ("having a tag
    /// wins") gives the tag back from them.
    @discardableResult
    private func untagOrphans() -> Bool {
        let known = Set(tags.map(\.id))
        let isOrphan: (ClipItem) -> Bool = { item in
            item.tagID.map { !known.contains($0) } ?? false
        }
        guard items.contains(where: isOrphan) else {
            return false
        }
        untag(stampingTagChange: false, where: isOrphan)
        return true
    }

    /// Drops expired concealed items, untagged items older than `maxAge` and the untagged overflow
    /// beyond `maxItems`. Tagged items are exempt from both age and cap.
    /// Hands over `deletions` (those of the calling operation) with the expiries (`expiryDeletion`) in one call.
    /// Returns whether anything was removed.
    @discardableResult
    private func prune(handingOver deletions: [SyncDeletion] = []) -> Bool {
        let kept = Self.pruned(items, now: now())
        guard kept != items else {
            recordDeletions(deletions)
            return false
        }
        let keptIDs = Set(kept.map(\.id))
        let expired = items.filter { !$0.isConcealed && !keptIDs.contains($0.id) }
        recordDeletions(deletions + expired.compactMap { expiryDeletion(of: SyncItem($0)) })
        items = kept
        return true
    }

    /// The rules of `prune()` on a list, so `applySync` can apply them before comparing with the current items.
    private static func pruned(_ items: [ClipItem], now current: Date) -> [ClipItem] {
        var kept = items
        kept.removeAll { item in
            if let expiresAt = item.expiresAt {
                return expiresAt <= current
            }
            guard item.tagID == nil else {
                return false
            }
            return current.timeIntervalSince(item.createdAt) > Config.maxAge
        }
        let overflow = kept.filter { $0.tagID == nil }.dropFirst(Config.maxItems).map(\.id)
        if !overflow.isEmpty {
            let dropped = Set(overflow)
            kept.removeAll { dropped.contains($0.id) }
        }
        return kept
    }

    private func persist() {
        persistence.saveHistory(items.filter { !$0.isConcealed }, tags: tags)
        onPersist?()
    }

    private nonisolated static func hash(of content: ClipContent) -> String {
        var hasher = SHA256()
        switch content {
        case .text(let text):
            hasher.update(data: Data("text:".utf8))
            hasher.update(data: Data(text.utf8))
        case .image(let data):
            hasher.update(data: Data("image:".utf8))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
