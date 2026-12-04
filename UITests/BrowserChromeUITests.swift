import UIKit
import XCTest

final class BrowserChromeUITests: XCTestCase {
    @MainActor
    func testChromeContrastAndStaleEdgeCover() throws {
        let app = XCUIApplication()
        let web = app.webViews.firstMatch
        let diagnostic = app.staticTexts["browser.chrome-diagnostic"]
        let heading = web.staticTexts["Browser chrome fixture"]
        let topControl = web.buttons["Top fixed control"]
        let bottomControl = web.buttons["Bottom fixed control"]

        func launch(nativeOnly: Bool) {
            app.launchArguments = ["--ui-testing", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launchEnvironment = ["BROWLINGO_TEST_LIBRARY": UUID().uuidString,
                                     "BROWLINGO_TEST_BROWSER_CHROME": "1",
                                     "BROWLINGO_TEST_BROWSER_CHROME_NATIVE": nativeOnly ? "1" : "0"]
            app.launch()
            XCTAssertTrue(heading.waitForExistence(timeout: 30))
            waitForMode(top: "automatic", bottom: "automatic")
        }

        func waitForMode(top: String, bottom: String, status: UIStatusBarStyle? = nil) {
            let prefix = "top=\(top) bottom=\(bottom) "
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard diagnostic.exists, diagnostic.label.hasPrefix(prefix), !diagnostic.label.contains("seq=0 ") else { return false }
                guard let status else { return true }
                return diagnostic.label.contains("status=\(status.rawValue) ")
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 8), .completed,
                           "Expected \(prefix), saw \(diagnostic.exists ? diagnostic.label : "no diagnostic")")
        }

        func select(_ name: String) {
            let action = web.buttons[name]
            XCTAssertTrue(action.waitForExistence(timeout: 6))
            XCTAssertTrue(action.isHittable)
            action.tap()
        }

        @discardableResult
        func capture(_ name: String) throws -> ScreenEvidence {
            let screenshot = XCUIScreen.main.screenshot()
            let image = try XCTUnwrap(screenshot.image.cgImage)
            let measurement = try ScreenEvidence(image: image)
            print("BROWSER CHROME \(name) \(diagnostic.exists ? diagnostic.label : "outside Browser") \(measurement)")
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            return measurement
        }

        launch(nativeOnly: true)
        select("Dark header")
        waitForMode(top: "pinned", bottom: "automatic", status: .default)
        let nativeSolid = try capture("01-native-solid")
        select("Mixed header")
        waitForMode(top: "cover", bottom: "pinned", status: .default)
        let nativeMixed = try capture("02-native-gradient")
        XCTAssertEqual(nativeMixed.top, nativeSolid.top, "The native-only comparator must reproduce the stale fill.")
        XCTAssertTrue(topControl.isHittable)
        app.terminate()

        launch(nativeOnly: false)
        let ordinary = try capture("03-ordinary")
        XCTAssertTrue(diagnostic.label.contains("cover=0/0"))
        XCTAssertGreaterThan(ordinary.top.red, 130)
        XCTAssertGreaterThan(ordinary.bottom.red, 130)
        select("First content button")
        XCTAssertTrue(web.buttons["First content button tapped"].waitForExistence(timeout: 5))

        select("Dark header")
        waitForMode(top: "pinned", bottom: "automatic", status: .lightContent)
        XCTAssertTrue(heading.isHittable)
        let dark = try capture("04-dark-header")
        XCTAssertEqual(dark.top, nativeSolid.top)
        XCTAssertGreaterThan(dark.whiteInk, dark.blackInk + 20)
        select("Top fixed control")
        XCTAssertTrue(web.buttons["Top fixed control tapped"].waitForExistence(timeout: 5))

        select("Light header")
        waitForMode(top: "pinned", bottom: "automatic", status: .darkContent)
        let light = try capture("05-light-header")
        XCTAssertGreaterThan(light.blackInk, light.whiteInk + 20)

        select("Both fixed")
        waitForMode(top: "pinned", bottom: "pinned", status: .lightContent)
        let both = try capture("06-both-fixed")
        select("Mixed header")
        waitForMode(top: "cover", bottom: "pinned", status: .darkContent)
        let mixedTop = try capture("07-top-cover")
        XCTAssertNotEqual(mixedTop.top, nativeMixed.top)
        XCTAssertGreaterThan(mixedTop.top.red, 240)
        XCTAssertGreaterThan(mixedTop.blackInk, 100)
        XCTAssertEqual(mixedTop.bottom, both.bottom)
        XCTAssertTrue(heading.isHittable)

        select("Mixed footer")
        waitForMode(top: "pinned", bottom: "cover", status: .lightContent)
        let mixedBottom = try capture("08-bottom-cover")
        XCTAssertEqual(mixedBottom.top, both.top)
        XCTAssertNotEqual(mixedBottom.bottom, both.bottom)
        XCTAssertGreaterThan(mixedBottom.bottom.red, 220)
        XCTAssertTrue(bottomControl.isHittable)
        select("Bottom fixed control")
        XCTAssertTrue(web.buttons["Bottom fixed control tapped"].waitForExistence(timeout: 5))

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        let outside = try capture("09-settings-status")
        XCTAssertGreaterThan(outside.top.red, 220)
        XCTAssertGreaterThan(outside.blackInk, 100)
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 8))

        select("Sticky header")
        waitForMode(top: "automatic", bottom: "automatic", status: .default)
        let swipe = web.coordinate(withNormalizedOffset: CGVector(dx: 0.89, dy: 0.85))
        swipe.press(forDuration: 0.08, thenDragTo: swipe.withOffset(CGVector(dx: 0, dy: -594)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        if !diagnostic.label.hasPrefix("top=pinned ") {
            swipe.press(forDuration: 0.08, thenDragTo: swipe.withOffset(CGVector(dx: 0, dy: -160)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        waitForMode(top: "pinned", bottom: "automatic", status: .lightContent)
        let sticky = try capture("10-sticky-engaged")
        let last = web.buttons["Last content button"]
        for _ in 0..<5 where !last.isHittable { web.swipeUp(velocity: .fast) }
        XCTAssertTrue(last.isHittable)
        last.tap()
        XCTAssertTrue(web.buttons["Last content button tapped"].waitForExistence(timeout: 5))
        let releasedState = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            diagnostic.exists && !diagnostic.label.hasPrefix("top=pinned ")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [releasedState], timeout: 8), .completed)
        let released = try capture("11-sticky-released")
        XCTAssertFalse(diagnostic.label.hasPrefix("top=pinned "))
        XCTAssertNotEqual(released.top, sticky.top)
    }

    private struct ScreenEvidence {
        struct RGB: Equatable {
            let red: Int
            let green: Int
            let blue: Int
        }

        let top: RGB
        let bottom: RGB
        let whiteInk: Int
        let blackInk: Int

        init(image: CGImage) throws {
            func pixels(x: Double, y: Double, width: Double, height: Double) throws -> [RGB] {
                let box = CGRect(x: x * Double(image.width), y: y * Double(image.height),
                                 width: width * Double(image.width), height: height * Double(image.height)).integral
                let crop = try XCTUnwrap(image.cropping(to: box))
                let context = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height,
                    bitsPerComponent: 8, bytesPerRow: 4 * crop.width, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
                let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                return (0..<(crop.width * crop.height)).map {
                    RGB(red: Int(bytes[$0 * 4]), green: Int(bytes[$0 * 4 + 1]), blue: Int(bytes[$0 * 4 + 2]))
                }
            }

            top = try XCTUnwrap(pixels(x: 0.10, y: 0.023, width: 0.003, height: 0.002).first)
            bottom = try XCTUnwrap(pixels(x: 0.12, y: 0.985, width: 0.003, height: 0.002).first)
            let status = try pixels(x: 0.14, y: 0.027, width: 0.13, height: 0.019)
            whiteInk = status.filter { $0.red > 218 && $0.green > 218 && $0.blue > 218 }.count
            blackInk = status.filter { $0.red < 25 && $0.green < 25 && $0.blue < 25 }.count
        }
    }
}
