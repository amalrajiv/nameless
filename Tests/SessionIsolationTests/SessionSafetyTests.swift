import Testing
@testable import SessionIsolation

@Suite("Wiping after time away (ISO-05)")
struct IdleWipeTests {
    @Test func wipesOnceTheTimeIsUp() {
        #expect(!IdleWipe.isDue(secondsAway: 14 * 60, minutes: 15, hasSession: true, isPlayingMedia: false, wipedThisAbsence: false))
        #expect(IdleWipe.isDue(secondsAway: 15 * 60, minutes: 15, hasSession: true, isPlayingMedia: false, wipedThisAbsence: false))
    }

    @Test func offMeansNever() {
        #expect(!IdleWipe.isDue(secondsAway: 99 * 3600, minutes: 0, hasSession: true, isPlayingMedia: false, wipedThisAbsence: false))
    }

    @Test func soundOrVideoCountsAsPresence() {
        #expect(!IdleWipe.isDue(secondsAway: 3600, minutes: 15, hasSession: true, isPlayingMedia: true, wipedThisAbsence: false))
    }

    @Test func nothingToWipeAndNotTwice() {
        #expect(!IdleWipe.isDue(secondsAway: 3600, minutes: 15, hasSession: false, isPlayingMedia: false, wipedThisAbsence: false))
        #expect(!IdleWipe.isDue(secondsAway: 3600, minutes: 15, hasSession: true, isPlayingMedia: false, wipedThisAbsence: true))
    }

    @Test func theSpecsDefault() {
        #expect(IdleWipe.standard == 15 && IdleWipe.choices.contains(IdleWipe.standard) && IdleWipe.choices.first == 0)
    }
}
