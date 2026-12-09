import Foundation
import Testing
@testable import hereby

@Suite struct IdleDelayTests {
    @Test @MainActor func idleLoopRelaxesToFifteenSecondsWhenIdleAndStaysOneSecondWhenActive() {
        #expect(Listener.idleDelay(active: true) == 1)
        #expect(Listener.idleDelay(active: false) == 15)
    }
}
