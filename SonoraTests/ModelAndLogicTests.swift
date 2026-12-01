import XCTest
@testable import Sonora

final class DriveFileTests: XCTestCase {
    private func decode(_ json: String) throws -> DriveFile {
        try JSONDecoder().decode(DriveFile.self, from: Data(json.utf8))
    }

    func testDecodesModifiedTimeWithFractionalSeconds() throws {
        let file = try decode(#"{"id":"a","name":"x.mp3","mimeType":"audio/mpeg","modifiedTime":"2024-05-06T07:08:09.123Z"}"#)
        XCTAssertNotNil(file.modifiedDate)
    }

    func testDecodesModifiedTimeWithoutFractionalSeconds() throws {
        let file = try decode(#"{"id":"a","name":"x.mp3","mimeType":"audio/mpeg","modifiedTime":"2024-05-06T07:08:09Z"}"#)
        XCTAssertNotNil(file.modifiedDate)
    }

    func testBadDateDoesNotFailDecoding() throws {
        let file = try decode(#"{"id":"a","name":"x.mp3","mimeType":"audio/mpeg","modifiedTime":"yesterday"}"#)
        XCTAssertNil(file.modifiedDate)
    }

    func testOptionalFieldsMayBeMissing() throws {
        let file = try decode(#"{"id":"a","name":"x.mp3","mimeType":"audio/mpeg"}"#)
        XCTAssertNil(file.size)
        XCTAssertNil(file.parents)
    }

    func testAudioAndFolderDetection() {
        XCTAssertTrue(DriveFile(id: "1", name: "a", mimeType: "audio/flac").isAudio)
        XCTAssertFalse(DriveFile(id: "2", name: "a", mimeType: "application/pdf").isAudio)
        XCTAssertTrue(DriveFile(id: "3", name: "a", mimeType: "application/vnd.google-apps.folder").isFolder)
    }
}

final class TrackTests: XCTestCase {
    func testDriveTrackIDIsStableAndUnique() {
        XCTAssertEqual(Track.stableID(for: "abc"), Track.stableID(for: "abc"))
        XCTAssertNotEqual(Track.stableID(for: "abc"), Track.stableID(for: "abd"))
    }

    func testDriveTrackExposesFileID() {
        let track = Track.driveTrack(from: DriveFile(id: "file123", name: "My Song.mp3", mimeType: "audio/mpeg"))
        XCTAssertEqual(track.driveFileID, "file123")
        XCTAssertEqual(track.title, "My Song")
        XCTAssertEqual(track.id, Track.stableID(for: "file123"))
    }

    func testLocalTrackHasNoDriveFileID() {
        XCTAssertNil(Track(title: "Local").driveFileID)
    }
}

final class LibrarySongMatchingTests: XCTestCase {
    private let local = LibrarySong.local(Track(title: "The Wall", artist: "Pink Floyd", album: "The Wall"))
    private let drive = LibrarySong.drive(DriveSong(file: DriveFile(id: "d1", name: "Café del Mar.mp3", mimeType: "audio/mpeg")))

    func testEmptyQueryMatchesEverything() {
        XCTAssertTrue(local.matches(""))
        XCTAssertTrue(local.matches("   "))
    }

    func testAllWordsMustMatchAcrossFields() {
        XCTAssertTrue(local.matches("pink wall"))
        XCTAssertFalse(local.matches("pink zeppelin"))
    }

    func testIgnoresCaseAndAccents() {
        XCTAssertTrue(drive.matches("CAFE"))
        XCTAssertTrue(drive.matches("café mar"))
    }

    func testFavoriteIDsMatchTrackIDs() {
        XCTAssertEqual(drive.favoriteID, Track.stableID(for: "d1"))
        XCTAssertEqual(drive.queueItem.track.id, drive.favoriteID)
    }
}

final class LoudnessGainTests: XCTestCase {
    func testQuietTrackIsBoostedButCapped() {
        let gain = LoudnessAnalyzer.gainDB(for: Loudness(rmsDB: -30, peakDB: -20), allowOver: 2)
        XCTAssertEqual(gain, LoudnessAnalyzer.maxBoost)
    }

    func testLoudTrackIsCutButCapped() {
        let gain = LoudnessAnalyzer.gainDB(for: Loudness(rmsDB: -3, peakDB: 0), allowOver: 2)
        XCTAssertEqual(gain, -LoudnessAnalyzer.maxCut)
    }

    func testBoostIsLimitedByPeaks() {
        // Wants +6 dB but peaks are already at -1 dBFS; with no allowance only +1 dB of room is left.
        let gain = LoudnessAnalyzer.gainDB(for: Loudness(rmsDB: -22, peakDB: -1), allowOver: 0)
        XCTAssertEqual(gain, 1, accuracy: 0.001)
    }

    func testTrackAtTargetNeedsNoGain() {
        let gain = LoudnessAnalyzer.gainDB(for: Loudness(rmsDB: LoudnessAnalyzer.targetRMS, peakDB: -6), allowOver: 2)
        XCTAssertEqual(gain, 0, accuracy: 0.001)
    }
}

@MainActor
final class EqualizerSettingsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        EqualizerSettings.shared.reset()
    }

    override func tearDown() {
        EqualizerSettings.shared.reset()
        super.tearDown()
    }

    func testFlatEqualizerAddsNoHeadroomCut() {
        XCTAssertEqual(EqualizerSettings.shared.effectiveGlobalGain, 0)
    }

    func testBoostLowersOutputToAvoidClipping() {
        EqualizerSettings.shared.setBand(0, gain: 6)
        XCTAssertEqual(EqualizerSettings.shared.effectiveGlobalGain, -6)
        XCTAssertEqual(EqualizerSettings.shared.presetName, EqualizerSettings.customPresetName)
    }

    func testCutsDoNotChangeOutputLevel() {
        EqualizerSettings.shared.setBand(3, gain: -8)
        XCTAssertEqual(EqualizerSettings.shared.effectiveGlobalGain, 0)
    }

    func testGainsAreClamped() {
        EqualizerSettings.shared.setBass(100)
        XCTAssertEqual(EqualizerSettings.shared.bass, EqualizerSettings.gainRange.upperBound)
    }

    func testPresetAppliesBands() {
        EqualizerSettings.shared.applyPreset(named: "Bass Boost")
        XCTAssertEqual(EqualizerSettings.shared.presetName, "Bass Boost")
        XCTAssertGreaterThan(EqualizerSettings.shared.bandGains[0], 0)
    }
}

@MainActor
final class FavoritesStoreTests: XCTestCase {
    func testToggleAddsAndRemoves() {
        let id = UUID()
        let store = FavoritesStore.shared
        XCTAssertFalse(store.contains(id))
        store.toggle(id)
        XCTAssertTrue(store.contains(id))
        store.toggle(id)
        XCTAssertFalse(store.contains(id))
    }
}

final class BuildExpiryTests: XCTestCase {
    func testParsesExpirationFromProfileBlob() throws {
        let expected = Date(timeIntervalSince1970: 1_800_000_000)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["Name": "Test", "ExpirationDate": expected], format: .xml, options: 0)

        // A provisioning profile is binary data wrapped around the XML plist.
        var blob = Data([0x30, 0x82, 0x01, 0xFF, 0x06, 0x09])
        blob.append(plist)
        blob.append(Data([0x00, 0x01, 0x02]))

        let parsed = try XCTUnwrap(BuildExpiry.parseExpiration(from: blob))
        XCTAssertEqual(parsed.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1)
    }

    func testReturnsNilWhenThereIsNoPlist() {
        XCTAssertNil(BuildExpiry.parseExpiration(from: Data([0x01, 0x02, 0x03])))
    }
}

@MainActor
final class GoogleConfigTests: XCTestCase {
    func testReversedSchemeFromFullClientID() {
        XCTAssertEqual(
            GoogleDriveAuthManager.reversedScheme(for: "123-abc.apps.googleusercontent.com"),
            "com.googleusercontent.apps.123-abc"
        )
    }

    func testReversedSchemeFromBarePrefix() {
        XCTAssertEqual(GoogleDriveAuthManager.reversedScheme(for: "123-abc"), "com.googleusercontent.apps.123-abc")
    }
}
