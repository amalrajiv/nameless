/// When Nameless wipes the session by itself (ISO-05, D-041).
public enum IdleWipe {
    /// Minutes away before the wipe. 0 is off; 15 is the spec's default.
    public static let choices = [0, 5, 15, 30, 60]
    public static let standard = 15

    /// Away means no keyboard, mouse or trackpad use anywhere on the Mac, so work in another app does not
    /// count. Sound or video playing counts as presence. Wipes once, and again only after the user came back.
    public static func isDue(secondsAway: Double, minutes: Int, hasSession: Bool, isPlayingMedia: Bool, wipedThisAbsence: Bool) -> Bool {
        minutes > 0 && hasSession && !isPlayingMedia && !wipedThisAbsence && secondsAway >= Double(minutes) * 60
    }
}
