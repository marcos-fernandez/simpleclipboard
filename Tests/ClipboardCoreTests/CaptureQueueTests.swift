import Foundation
import os
import Testing
@testable import ClipboardCore

/// Converting a large TIFF to PNG and hashing it took seconds on the main thread, freezing ⇧⌘V and the panel. Moved
/// off it, the history must still read as it was copied: same order, same classification, nothing half-added.
@MainActor
struct CaptureQueueTests {
    let persistence = InMemoryPersistence()
    let safari = SourceApp(bundleID: "com.apple.Safari", name: "Safari")
    let onePassword = SourceApp(bundleID: "com.1password.1password", name: "1Password")
    let universalClipboard = SourceApp(bundleID: nil, name: Config.universalClipboardName)
    let png = Data([0x89, 0x50, 0x4E, 0x47])
    /// Calls to the converter, and whether any ran on the main thread.
    let conversions = OSAllocatedUnfairLock(initialState: (count: 0, onMain: false))

    func makeQueue(converting result: Data?) -> (HistoryStore, CaptureQueue) {
        let store = HistoryStore(persistence: persistence)
        let queue = CaptureQueue(store: store) { [conversions] _ in
            conversions.withLock { $0 = ($0.count + 1, $0.onMain || Thread.isMainThread) }
            return result
        }
        return (store, queue)
    }

    @Test func capturesAreAddedInTheOrderTheyWereCopied() {
        // A text copied while a large image was still converting is the newer copy: it must not jump ahead of it.
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data([1]))), source: safari, concealed: false)
        queue.add(.text("copied after"), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.map(\.kind) == [.text, .image])
        #expect(store.imageData(for: store.items[1]) == png)
    }

    @Test func theConversionRunsOffTheMainThread() {
        let (_, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data([1]))), source: safari, concealed: false)

        queue.flush()

        #expect(conversions.withLock { $0 } == (1, false))
    }

    @Test func aCaptureThatCannotBeConvertedIsDroppedAndTheNextOneIsStillAdded() {
        let (store, queue) = makeQueue(converting: nil)
        queue.add(.image(.tiff(Data([1]))), source: safari, concealed: false)
        queue.add(.text("next"), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.map(\.text) == ["next"])
        #expect(persistence.images.isEmpty)
    }

    @Test func aConvertedImageOverTheLimitIsDropped() {
        let (store, queue) = makeQueue(converting: Data(count: Config.maxImageBytes + 1))
        queue.add(.image(.tiff(Data([1]))), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.isEmpty)
        #expect(persistence.images.isEmpty)
    }

    @Test func aTIFFLargerThanTheImageLimitIsStillConverted() {
        // A TIFF is uncompressed: its size says little about the PNG it becomes, which is what the limit is for.
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data(count: Config.maxImageBytes + 1))), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.count == 1)
    }

    @Test func aTIFFOverItsBoundIsRefusedWithoutConverting() {
        // Beyond it the PNG could only fit with a compression no real image reaches: converting would burn seconds
        // and memory for nothing.
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data(count: Config.maxTIFFBytes + 1))), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.isEmpty)
        #expect(conversions.withLock { $0.count } == 0)
    }

    @Test func aPNGOverTheLimitIsRefusedBeforeQueueing() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.png(Data(count: Config.maxImageBytes + 1))), source: safari, concealed: false)

        queue.flush()

        #expect(store.items.isEmpty)
    }

    @Test func aConcealedImageStaysInMemoryOnly() {
        // The classification is made when the copy is read; converting later must not turn a 1Password image into
        // a file on disk.
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data([1]))), source: onePassword, concealed: true)

        queue.flush()

        #expect(store.items.map(\.isConcealed) == [true])
        #expect(store.items.first?.sourceAppBundleID == onePassword.bundleID)
        #expect(store.imageData(for: store.items[0]) == png)
        #expect(persistence.images.isEmpty)
        #expect(persistence.stored.isEmpty)
    }

    // MARK: copies from another device

    @Test func aCopyFromAnotherDeviceWaitsBeforeItIsRecorded() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("from the phone"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.flush()

        queue.deliverHeld(now: 159)
        #expect(store.items.isEmpty)

        queue.deliverHeld(now: 160)
        #expect(store.items.map(\.text) == ["from the phone"])
        #expect(store.items.map(\.sourceAppName) == ["Universal Clipboard"])
    }

    // Copied on another Mac, which recorded it with the app it came from and published it: recorded here too
    // under another name it would be the newer copy, and every Mac would end with this Mac's name for it.
    @Test func aCopyFromAnotherMacThatTheSyncBroughtKeepsTheAppItWasCopiedFrom() throws {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("from the other Mac"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.flush()
        let other = HistoryStore(persistence: InMemoryPersistence())
        other.add(.text("from the other Mac"), source: safari, concealed: false)
        let snapshot = other.syncSnapshot()
        store.applySync(SyncMerge.Result(items: snapshot.items, tags: snapshot.tags))
        let syncedID = try #require(store.items.first?.id)

        queue.deliverHeld(now: 160)

        #expect(store.items.map(\.id) == [syncedID])
        #expect(store.items.map(\.sourceAppName) == ["Safari"])
        #expect(store.items.map(\.sourceAppBundleID) == ["com.apple.Safari"])
    }

    // Copied again on the phone, it is what the user wants at hand: it goes to the front as any copy made again,
    // and stays under the app it was first copied from.
    @Test func aCopyFromAnotherDeviceOfSomethingInTheHistoryTakesItToTheFront() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("address"), source: safari, concealed: false)
        queue.add(.text("newer"), source: safari, concealed: false)
        queue.flush()
        #expect(store.items.map(\.text) == ["newer", "address"])

        queue.add(.text("address"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.flush()
        queue.deliverHeld(now: 160)

        #expect(store.items.map(\.text) == ["address", "newer"])
        #expect(store.items.map(\.sourceAppName) == ["Safari", "Safari"])
    }

    @Test func aCopyThatIsNotHeldIsRecordedAtOnce() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("from the phone"), source: universalClipboard, concealed: false)

        queue.flush()

        #expect(store.items.map(\.text) == ["from the phone"])
    }

    @Test func whatIsCopiedHereWhileAnotherCopyWaitsIsRecordedAtOnce() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("from the phone"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.add(.text("copied here"), source: safari, concealed: false)
        queue.flush()

        #expect(store.items.map(\.text) == ["copied here"])

        queue.deliverHeld(now: 160)
        #expect(store.items.map(\.text) == ["from the phone", "copied here"])
    }

    // The image is converted while it waits, but its file is only written when it is recorded.
    @Test func aHeldImageIsOnlyWrittenWhenItIsRecorded() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.image(.tiff(Data([1]))), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.flush()
        #expect(persistence.images.isEmpty)

        queue.deliverHeld(now: 160)

        #expect(store.items.map(\.kind) == [.image])
        #expect(persistence.images.count == 1)
    }

    @Test func aCopyStillWaitingAtQuitIsRecordedRatherThanLost() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("from the phone"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.flush()

        queue.deliverHeld(now: .infinity)

        #expect(store.items.map(\.text) == ["from the phone"])
    }

    @Test func eachHeldCopyIsRecordedWhenItsOwnTimeComes() {
        let (store, queue) = makeQueue(converting: png)
        queue.add(.text("first"), source: universalClipboard, concealed: false, heldUntil: 160)
        queue.add(.text("second"), source: universalClipboard, concealed: false, heldUntil: 190)
        queue.flush()

        queue.deliverHeld(now: 160)
        #expect(store.items.map(\.text) == ["first"])

        queue.deliverHeld(now: 190)
        #expect(store.items.map(\.text) == ["second", "first"])
    }
}
