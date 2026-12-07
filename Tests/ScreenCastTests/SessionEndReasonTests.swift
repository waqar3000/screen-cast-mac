import XCTest
@testable import ScreenCast

final class SessionEndReasonTests: XCTestCase {
    /// A network drop or the receiver closing the connection gets a reconnect attempt;
    /// someone stopping the cast from the TV on purpose must end it for good.
    func testOnlyIntentionalStopsAreFinal() {
        XCTAssertTrue(SessionEndReason.networkLost.isReconnectable)
        XCTAssertTrue(SessionEndReason.closedByReceiver.isReconnectable)
        XCTAssertFalse(SessionEndReason.stoppedRemotely.isReconnectable)
    }

    func testEveryReasonHasAUserFacingMessage() {
        for reason in [SessionEndReason.networkLost, .closedByReceiver, .stoppedRemotely] {
            XCTAssertFalse(reason.message.isEmpty)
        }
    }
}
