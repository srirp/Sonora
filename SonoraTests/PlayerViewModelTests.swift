import XCTest
@testable import Sonora

/// Queue, shuffle and repeat logic. Tracks have no file URL, so no audio is actually loaded.
@MainActor
final class PlayerViewModelTests: XCTestCase {
    private var vm: PlayerViewModel!

    override func setUp() {
        super.setUp()
        vm = PlayerViewModel()
    }

    override func tearDown() {
        vm = nil
        // The view model saves its session to UserDefaults; don't leave test data in the app's saved state.
        ["sonora_session_queue", "sonora_session_state", "sonora_play_history", "sonora_last_playlist_id"]
            .forEach { UserDefaults.standard.removeObject(forKey: $0) }
        super.tearDown()
    }

    private func items(_ count: Int) -> [QueueItem] {
        (0..<count).map { QueueItem(track: Track(title: "Song \($0)"), file: nil) }
    }

    private var titles: [String] { vm.queue.map(\.title) }

    func testPlayStartsAtRequestedIndex() {
        vm.play(items: items(5), startIndex: 2)
        XCTAssertEqual(vm.currentIndex, 2)
        XCTAssertEqual(vm.currentTrack?.title, "Song 2")
        XCTAssertFalse(vm.isShuffled)
    }

    func testPlayIgnoresInvalidStartIndex() {
        vm.play(items: items(3), startIndex: 7)
        XCTAssertTrue(vm.queue.isEmpty)
    }

    func testNextAndPreviousStayInBounds() {
        vm.play(items: items(3), startIndex: 2)
        XCTAssertFalse(vm.canPlayNext)
        vm.playNext()
        XCTAssertEqual(vm.currentIndex, 2)

        vm.play(items: items(3), startIndex: 0)
        XCTAssertFalse(vm.canPlayPrevious)
    }

    func testRepeatAllWrapsAround() {
        vm.play(items: items(3), startIndex: 2)
        vm.repeatMode = .all
        XCTAssertTrue(vm.canPlayNext)
        vm.playNext()
        XCTAssertEqual(vm.currentIndex, 0)
    }

    func testRepeatModeCycles() {
        XCTAssertEqual(vm.repeatMode, .off)
        vm.cycleRepeatMode()
        XCTAssertEqual(vm.repeatMode, .all)
        vm.cycleRepeatMode()
        XCTAssertEqual(vm.repeatMode, .one)
        vm.cycleRepeatMode()
        XCTAssertEqual(vm.repeatMode, .off)
    }

    func testPreviousRestartsSongAfterThreeSeconds() {
        vm.play(items: items(3), startIndex: 1)
        vm.playbackEngineTimeDidChange(currentTime: 10, duration: 100)
        vm.playPrevious()
        XCTAssertEqual(vm.currentIndex, 1, "Should restart the current song, not go back")
    }

    func testPreviousGoesBackEarlyInSong() {
        vm.play(items: items(3), startIndex: 1)
        vm.playbackEngineTimeDidChange(currentTime: 1, duration: 100)
        vm.playPrevious()
        XCTAssertEqual(vm.currentIndex, 0)
    }

    func testShuffleKeepsCurrentSongAndAllSongs() {
        vm.play(items: items(20), startIndex: 5)
        let before = Set(titles)
        vm.setShuffle(true)

        XCTAssertTrue(vm.isShuffled)
        XCTAssertEqual(vm.currentTrack?.title, "Song 5")
        XCTAssertEqual(vm.queue[vm.currentIndex].title, "Song 5")
        XCTAssertEqual(Set(titles), before)
        XCTAssertEqual(vm.queue.count, 20)
    }

    func testUnshuffleRestoresOriginalOrder() {
        vm.play(items: items(10), startIndex: 0)
        let original = titles
        vm.setShuffle(true)
        vm.setShuffle(false)

        XCTAssertEqual(titles, original)
        XCTAssertEqual(vm.queue[vm.currentIndex].title, vm.currentTrack?.title)
    }

    func testShuffledPlayStartsWithChosenSong() {
        vm.play(items: items(10), startIndex: 4, shuffled: true)
        XCTAssertEqual(vm.currentIndex, 0)
        XCTAssertEqual(vm.currentTrack?.title, "Song 4")
        XCTAssertTrue(vm.isShuffled)
    }

    func testQueueNextInsertsRightAfterCurrent() {
        vm.play(items: items(3), startIndex: 0)
        vm.queueNext(QueueItem(track: Track(title: "Inserted"), file: nil))
        XCTAssertEqual(titles, ["Song 0", "Inserted", "Song 1", "Song 2"])
    }

    func testQueueLastAppends() {
        vm.play(items: items(2), startIndex: 0)
        vm.queueLast(QueueItem(track: Track(title: "Last"), file: nil))
        XCTAssertEqual(titles.last, "Last")
    }

    func testRemoveUpcomingNeverRemovesCurrentOrPlayed() {
        vm.play(items: items(5), startIndex: 2)
        vm.removeUpcoming(at: IndexSet(integer: 0)) // "Song 3"
        XCTAssertEqual(titles, ["Song 0", "Song 1", "Song 2", "Song 4"])
        XCTAssertEqual(vm.currentTrack?.title, "Song 2")
    }

    func testMoveUpcomingReorders() {
        vm.play(items: items(4), startIndex: 0)
        vm.moveUpcoming(from: IndexSet(integer: 0), to: 3) // move "Song 1" to the end
        XCTAssertEqual(titles, ["Song 0", "Song 2", "Song 3", "Song 1"])
    }

    func testSleepAtEndOfSongStopsInsteadOfAdvancing() {
        vm.play(items: items(3), startIndex: 0)
        vm.sleepAfterCurrentSong()
        XCTAssertTrue(vm.isSleepTimerActive)
        vm.playbackEngineTrackDidFinish()
        XCTAssertEqual(vm.currentIndex, 0)
        XCTAssertFalse(vm.isSleepTimerActive)
    }

    func testCancelSleepTimer() {
        vm.startSleepTimer(minutes: 15)
        XCTAssertNotNil(vm.sleepEndDate)
        vm.cancelSleepTimer()
        XCTAssertFalse(vm.isSleepTimerActive)
    }
}
