import Testing
@testable import ClipboardCore

/// The classifier is the only thing standing between a copied password and the
/// on-disk history, so each rule is pinned explicitly.
struct PasteboardClassifierTests {
    let plainText: Set<String> = ["public.utf8-plain-text"]

    /// The classifier with the lists of a new install, which is what most tests are about.
    private func classify(
        types: Set<String>,
        sourceBundleID: String?,
        recentSourceBundleIDs: Set<String> = [],
        concealedSourceBundleIDs: Set<String> = Config.concealedSourceBundleIDs,
        ignoredSourceBundleIDs: Set<String> = Config.ignoredSourceBundleIDs
    ) -> Classification {
        PasteboardClassifier.classify(
            types: types,
            sourceBundleID: sourceBundleID,
            recentSourceBundleIDs: recentSourceBundleIDs,
            concealedSourceBundleIDs: concealedSourceBundleIDs,
            ignoredSourceBundleIDs: ignoredSourceBundleIDs
        )
    }

    @Test func plainCopyFromRegularAppIsNormal() {
        #expect(classify(types: plainText, sourceBundleID: "com.apple.Safari") == .normal)
    }

    // Universal Clipboard handing over a copy made on another device: the app in front here is not where it was
    // copied (with the screen locked it is the login window), so nothing that goes by that app applies.
    @Test(arguments: ["com.apple.Safari", "com.apple.loginwindow", "com.1password.1password", nil])
    func whatWasCopiedOnAnotherDeviceIsToldApartWhateverIsInFront(sourceBundleID: String?) {
        let remote = plainText.union([Config.remoteClipboardType])
        #expect(classify(types: remote, sourceBundleID: sourceBundleID) == .normal)
        #expect(PasteboardClassifier.isRemote(types: remote))
        #expect(!PasteboardClassifier.isRemote(types: plainText))
        // As macOS writes it: another spelling would let every such copy through as one made here.
        #expect(Config.remoteClipboardType == "com.apple.is-remote-clipboard")
    }

    @Test func whatWasCopiedOnAnotherDeviceIsNotIgnoredForTheAppInFront() {
        let remote = plainText.union([Config.remoteClipboardType])
        let ignored: Set<String> = ["com.example.Ignored"]
        #expect(
            classify(types: remote, sourceBundleID: "com.example.Ignored", ignoredSourceBundleIDs: ignored) == .normal
        )
    }

    // The polling race of the apps in front does not apply either: none of them is where it was copied.
    @Test func whatWasCopiedOnAnotherDeviceIsNotTakenForACopyOfASecuredApp() {
        let remote = plainText.union([Config.remoteClipboardType])
        #expect(
            classify(
                types: remote, sourceBundleID: "com.apple.Safari", recentSourceBundleIDs: ["com.1password.1password"]
            ) == .normal
        )
        #expect(classify(types: remote, sourceBundleID: "com.apple.Passwords") == .normal)
    }

    // A password copied on the other device: hidden here too, and it never leaves this Mac.
    @Test func aConcealedCopyFromAnotherDeviceIsConcealed() {
        let types = plainText.union([Config.remoteClipboardType, Config.concealedType])
        #expect(classify(types: types, sourceBundleID: "com.apple.Safari") == .concealed)
    }

    @Test func whatTheAppItselfPastedIsIgnoredEvenFromAnotherDevice() {
        let types = plainText.union([Config.remoteClipboardType, Config.ownMarkerType])
        #expect(classify(types: types, sourceBundleID: "com.apple.Safari") == .ignore)
    }

    @Test func aCopyIsNamedAfterTheAppInFrontButNotOneFromAnotherDevice() {
        let safari = SourceApp(bundleID: "com.apple.Safari", name: "Safari")
        let remote = plainText.union([Config.remoteClipboardType])

        #expect(PasteboardClassifier.source(types: plainText, frontApp: safari) == safari)
        #expect(
            PasteboardClassifier.source(types: remote, frontApp: safari)
                == SourceApp(bundleID: nil, name: "Universal Clipboard")
        )
    }

    // The source is the only mark of such a copy in the history: an app that happens to have no bundle ID, or one
    // that happens to have that name, is not taken for it.
    @Test func onlyTheSourceOfACopyFromAnotherDeviceIsUniversalClipboard() {
        #expect(PasteboardClassifier.isUniversalClipboard(bundleID: nil, name: "Universal Clipboard"))
        #expect(!PasteboardClassifier.isUniversalClipboard(bundleID: "com.apple.Safari", name: "Safari"))
        #expect(!PasteboardClassifier.isUniversalClipboard(bundleID: nil, name: "Some Tool"))
        #expect(!PasteboardClassifier.isUniversalClipboard(bundleID: "com.example.Tool", name: "Universal Clipboard"))
    }

    @Test func concealedMarkerMakesItemConcealedWhateverTheSource() {
        // 1Password's browser extension copies from the browser, not from 1Password.
        let types = plainText.union([Config.concealedType])
        #expect(classify(types: types, sourceBundleID: "com.apple.Safari") == .concealed)
    }

    @Test func copyFrom1PasswordWithoutMarkerIsStillConcealed() {
        #expect(classify(types: plainText, sourceBundleID: "com.1password.1password") == .concealed)
    }

    @Test(arguments: [Config.transientType, Config.autoGeneratedType])
    func transientAndAutoGeneratedAreIgnored(type: String) {
        #expect(classify(types: plainText.union([type]), sourceBundleID: nil) == .ignore)
    }

    @Test func transientWinsOverConcealed() {
        // Nothing transient should ever be stored, not even for 10 minutes.
        let types = plainText.union([Config.transientType, Config.concealedType])
        #expect(classify(types: types, sourceBundleID: nil) == .ignore)
    }

    @Test func keychainAccessIsIgnored() {
        #expect(classify(types: plainText, sourceBundleID: "com.apple.keychainaccess") == .ignore)
    }

    @Test func appsOfTheGivenListAreIgnoredInsteadOfTheDefaultOnes() {
        // The list of the settings: an app added to it is ignored, and one removed from it is recorded again.
        let ignored: Set<String> = ["com.apple.Notes"]
        #expect(classify(
            types: plainText, sourceBundleID: "com.apple.Notes", ignoredSourceBundleIDs: ignored
        ) == .ignore)
        #expect(classify(
            types: plainText, sourceBundleID: "com.apple.Safari", recentSourceBundleIDs: ["com.apple.Notes"],
            ignoredSourceBundleIDs: ignored
        ) == .ignore)
        #expect(classify(
            types: plainText, sourceBundleID: "com.apple.keychainaccess", ignoredSourceBundleIDs: ignored
        ) == .normal)
    }

    @Test func aPasswordManagerOfTheGivenListIsIgnoredNotConcealed() {
        // Added by the user to "Ignored Apps": nothing is stored, not even in memory for 10 minutes.
        let ignored: Set<String> = ["com.1password.1password"]
        #expect(classify(
            types: plainText, sourceBundleID: "com.1password.1password", ignoredSourceBundleIDs: ignored
        ) == .ignore)
        #expect(classify(
            types: plainText.union([Config.concealedType]), sourceBundleID: "com.1password.1password",
            ignoredSourceBundleIDs: ignored
        ) == .ignore)
    }

    @Test func appsOfTheGivenSecuredListAreConcealedInsteadOfTheDefaultOnes() {
        let secured: Set<String> = ["com.apple.Notes"]
        #expect(classify(
            types: plainText, sourceBundleID: "com.apple.Notes", concealedSourceBundleIDs: secured
        ) == .concealed)
        #expect(classify(
            types: plainText, sourceBundleID: "com.apple.Safari", recentSourceBundleIDs: ["com.apple.Notes"],
            concealedSourceBundleIDs: secured
        ) == .concealed)
        #expect(classify(
            types: plainText, sourceBundleID: "com.1password.1password", concealedSourceBundleIDs: secured
        ) == .normal)
    }

    @Test func theConcealedMarkConcealsWhateverTheSecuredList() {
        // 1Password removed from "Secured Apps" still marks what it copies.
        #expect(classify(
            types: plainText.union([Config.concealedType]), sourceBundleID: "com.1password.1password",
            concealedSourceBundleIDs: []
        ) == .concealed)
    }

    @Test func ownPasteMarkerIsIgnoredSoPastesAreNotReRecorded() {
        let types = plainText.union([Config.ownMarkerType])
        #expect(classify(types: types, sourceBundleID: nil) == .ignore)
    }

    @Test func finderFileCopyIsIgnoredInsteadOfStoringTheFileName() {
        // Review focus 2: Finder puts the file name as plain text next to the file URL.
        let types = plainText.union([Config.fileURLType])
        #expect(classify(types: types, sourceBundleID: "com.apple.finder") == .ignore)
    }

    @Test func copyRightAfter1PasswordLostFocusIsStillConcealed() {
        // The monitor polls every 0.5 s: by then 1Password may have handed focus back
        // to the browser, and a password without the marker must not reach disk.
        let result = classify(
            types: plainText,
            sourceBundleID: "com.apple.Safari",
            recentSourceBundleIDs: ["com.1password.1password"]
        )
        #expect(result == .concealed)
    }

    @Test func copyFromApplePasswordsAppIsConcealed() {
        // Apple's Passwords app does not put the concealed marker on the pasteboard, so
        // without its bundle ID a copied password would be saved as plain text and synced.
        #expect(classify(types: plainText, sourceBundleID: "com.apple.Passwords") == .concealed)
    }

    @Test func copyRightAfterApplePasswordsLostFocusIsStillConcealed() {
        // Same polling race as with 1Password: focus may already be back on another app.
        let result = classify(
            types: plainText,
            sourceBundleID: "com.apple.Safari",
            recentSourceBundleIDs: ["com.apple.Passwords"]
        )
        #expect(result == .concealed)
    }

    @Test func copyRightAfterKeychainAccessLostFocusIsIgnored() {
        // Same polling race: a password copied in Keychain Access and ⌘Tab within 0.5 s must not reach disk.
        let result = classify(
            types: plainText,
            sourceBundleID: "com.apple.Safari",
            recentSourceBundleIDs: ["com.apple.keychainaccess"]
        )
        #expect(result == .ignore)
    }

    @Test func recentlyDeactivatedIgnoredAppWinsOverConcealed() {
        // Ignored means not stored at all, not even in memory for 10 minutes.
        let concealedTypes = plainText.union([Config.concealedType])
        #expect(classify(
            types: concealedTypes,
            sourceBundleID: "com.apple.Safari",
            recentSourceBundleIDs: ["com.apple.keychainaccess"]
        ) == .ignore)
        #expect(classify(
            types: plainText,
            sourceBundleID: "com.apple.Safari",
            recentSourceBundleIDs: ["com.1password.1password", "com.apple.keychainaccess"]
        ) == .ignore)
    }
}
