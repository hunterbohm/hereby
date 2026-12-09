import ActivityKit
import Foundation

/// The Lock Screen and Dynamic Island's view of one in-person recording.
struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When the recording would have started had it never been paused, so a system timer counting from here shows
        /// the recorded time without the app waking to update it.
        var timerStart: Date
        /// Seconds recorded at the moment of pausing. Nil while recording.
        var pausedAt: TimeInterval?
        var marks: Int
    }

    var title: String
}
