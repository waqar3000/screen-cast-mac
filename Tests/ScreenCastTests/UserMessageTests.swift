import ScreenCaptureKit
import XCTest
@testable import ScreenCast

final class UserMessageTests: XCTestCase {
    /// Errors the app writes itself already speak plainly and pass through unchanged.
    func testAppAndCastErrorsPassThrough() {
        XCTAssertEqual(AppModel.userMessage(for: AppError.noWindow), AppError.noWindow.localizedDescription)
        XCTAssertEqual(AppModel.userMessage(for: CastError.disconnected), CastError.disconnected.localizedDescription)
    }

    /// Network internals must never reach the user as-is.
    func testNetworkErrorsArePlain() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 51)  // ENETUNREACH
        let message = AppModel.userMessage(for: posix)
        XCTAssertFalse(message.contains("51"))
        XCTAssertTrue(message.contains("Wi-Fi"))
    }

    /// ScreenCaptureKit errors get a plain message too.
    func testStreamErrorsArePlain() {
        let streamError = NSError(domain: SCStreamErrorDomain, code: -3802)
        XCTAssertEqual(AppModel.userMessage(for: streamError),
                       "macOS stopped the screen capture. Try casting again.")
    }

    /// Anything unknown falls back to a generic message with no technical detail.
    func testUnknownErrorsAreGeneric() {
        let weird = NSError(domain: "com.example.internal", code: 42,
                            userInfo: [NSLocalizedDescriptionKey: "flux capacitor overflow at 0x1f"])
        let message = AppModel.userMessage(for: weird)
        XCTAssertFalse(message.contains("flux"))
        XCTAssertFalse(message.contains("0x1f"))
    }
}
