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

        func waitForEvidence(_ dom: String, settled: Bool = true) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                diagnostic.exists && diagnostic.label.contains("dom=\(dom) ") &&
                    (!settled || diagnostic.label.contains("settled=true "))
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 8), .completed,
                           "Expected \(dom), saw \(diagnostic.exists ? diagnostic.label : "no diagnostic")")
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

        func scrollPastSticky(nativeOnly: Bool) throws -> (engaged: ScreenEvidence, released: ScreenEvidence) {
            select("Sticky header")
            waitForEvidence("plain/plain", settled: false)
            if !nativeOnly { waitForMode(top: "automatic", bottom: "automatic", status: .default) }
            let swipe = web.coordinate(withNormalizedOffset: CGVector(dx: 0.89, dy: 0.85))
            swipe.press(forDuration: 0.08, thenDragTo: swipe.withOffset(CGVector(dx: 0, dy: -594)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
            if !diagnostic.label.hasPrefix("top=pinned ") {
                swipe.press(forDuration: 0.08, thenDragTo: swipe.withOffset(CGVector(dx: 0, dy: -160)),
                            withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            waitForMode(top: "pinned", bottom: "automatic", status: nativeOnly ? .default : .lightContent)
            waitForEvidence("solid/plain")
            let engaged = try capture(nativeOnly ? "02d-native-sticky" : "10-sticky-engaged")
            let last = web.buttons["Last content button"]
            for _ in 0..<5 where !last.isHittable { web.swipeUp(velocity: .fast) }
            XCTAssertTrue(last.isHittable)
            last.tap()
            XCTAssertTrue(web.buttons["Last content button tapped"].waitForExistence(timeout: 5))
            waitForEvidence("plain/plain")
            XCTAssertFalse(diagnostic.label.hasPrefix("top=pinned "))
            return (engaged, try capture(nativeOnly ? "02e-native-sticky-settled" : "11-sticky-settled"))
        }

        launch(nativeOnly: true)
        waitForEvidence("plain/plain")
        let nativeOrdinary = try capture("00-native-ordinary")
        select("Dark header")
        waitForMode(top: "pinned", bottom: "automatic", status: .default)
        let nativeSolid = try capture("01-native-solid")
        select("Mixed header")
        waitForMode(top: "cover", bottom: "pinned", status: .default)
        let nativeMixed = try capture("02-native-gradient")
        XCTAssertEqual(nativeMixed.top, nativeSolid.top, "The native-only comparator must reproduce the stale fill.")
        XCTAssertTrue(topControl.isHittable)

        select("Both fixed")
        waitForMode(top: "pinned", bottom: "pinned", status: .default)
        waitForEvidence("solid/solid")
        let nativeBoth = try capture("02a-native-both-fixed")
        XCTAssertEqual(nativeBoth.top, nativeSolid.top)
        XCTAssertGreaterThan(nativeBoth.bottom.red, nativeBoth.bottom.green + 30)
        select("Mixed footer")
        waitForEvidence("solid/uncertain")
        let nativeFooterGradient = try capture("02b-native-footer-gradient")
        XCTAssertEqual(nativeFooterGradient.top, nativeBoth.top)
        let nativeRetainedFooter = nativeFooterGradient.bottom.matches(nativeBoth.bottom)
        print("BROWSER CHROME native footer retained its solid RGB after settling: \(nativeRetainedFooter)")

        app.terminate()
        launch(nativeOnly: true)
        let nativeSticky = try scrollPastSticky(nativeOnly: true)
        let nativeRetainedSticky = nativeSticky.released.top.matches(nativeSticky.engaged.top)
        print("BROWSER CHROME native sticky retained its solid RGB after settling: \(nativeRetainedSticky)")
        app.terminate()

        launch(nativeOnly: false)
        waitForEvidence("plain/plain", settled: false)
        let darkAppearance = diagnostic.label.contains("appearance=dark ")
        let fallbackStatus: UIStatusBarStyle = darkAppearance ? .lightContent : .darkContent
        let ordinary = try capture("03-ordinary")
        XCTAssertTrue(diagnostic.label.contains("cover=0/0"))
        waitForEvidence("plain/plain")
        let settledOrdinary = try capture("03a-ordinary-settled")
        XCTAssertTrue(diagnostic.label.contains("cover=0/0"))
        XCTAssertTrue(ordinary.top.matches(nativeOrdinary.top))
        XCTAssertTrue(settledOrdinary.top.matches(nativeOrdinary.top))
        XCTAssertTrue(settledOrdinary.bottom.matches(nativeOrdinary.bottom))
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
        waitForEvidence("solid/solid")
        let both = try capture("06-both-fixed")
        XCTAssertTrue(diagnostic.label.contains("cover=0/0"))
        XCTAssertTrue(both.top.matches(nativeBoth.top))
        XCTAssertTrue(both.bottom.matches(nativeBoth.bottom))
        select("Mixed header")
        waitForMode(top: "cover", bottom: "pinned", status: fallbackStatus)
        let mixedTop = try capture("07-top-cover")
        XCTAssertNotEqual(mixedTop.top, nativeMixed.top)
        XCTAssertFalse(settledOrdinary.top.matches(mixedTop.top), "Ordinary chrome lost its page backdrop.")
        if darkAppearance {
            XCTAssertLessThan(mixedTop.top.red, 25)
            XCTAssertGreaterThan(mixedTop.whiteInk, 100)
        } else {
            XCTAssertGreaterThan(mixedTop.top.red, 240)
            XCTAssertGreaterThan(mixedTop.blackInk, 100)
        }
        XCTAssertEqual(mixedTop.bottom, both.bottom)
        XCTAssertTrue(heading.isHittable)

        select("Mixed footer")
        waitForMode(top: "pinned", bottom: nativeRetainedFooter ? "cover" : "automatic", status: .lightContent)
        waitForEvidence("solid/uncertain")
        let mixedBottom = try capture("08-bottom-cover")
        XCTAssertEqual(mixedBottom.top, both.top)
        XCTAssertFalse(mixedBottom.bottom.matches(both.bottom), "The solid footer color remained in the chrome.")
        if nativeRetainedFooter {
            if darkAppearance {
                XCTAssertLessThan(mixedBottom.bottom.red, 75)
            } else {
                XCTAssertGreaterThan(mixedBottom.bottom.red, 220)
            }
        } else {
            XCTAssertTrue(mixedBottom.bottom.matches(nativeFooterGradient.bottom),
                          "The app covered a footer the compositor had already updated.")
        }
        XCTAssertTrue(bottomControl.isHittable)
        select("Bottom fixed control")
        XCTAssertTrue(web.buttons["Bottom fixed control tapped"].waitForExistence(timeout: 5))

        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        let outside = try capture("09-settings-status")
        if darkAppearance {
            XCTAssertLessThan(outside.top.red, 75)
            XCTAssertGreaterThan(outside.whiteInk, 100)
        } else {
            XCTAssertGreaterThan(outside.top.red, 220)
            XCTAssertGreaterThan(outside.blackInk, 100)
        }
        app.tabBars.buttons["Browser"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 8))

        let sticky = try scrollPastSticky(nativeOnly: false)
        XCTAssertTrue(sticky.engaged.top.matches(nativeSticky.engaged.top))
        XCTAssertFalse(sticky.released.top.matches(sticky.engaged.top))
        let stickyCoverRemained = diagnostic.label.hasPrefix("top=cover ")
        if stickyCoverRemained {
            XCTAssertTrue(nativeRetainedSticky, "The app covered a released sticky edge the compositor had already updated.")
            XCTAssertTrue(sticky.released.top.matches(mixedTop.top))
        } else if !nativeRetainedSticky {
            XCTAssertTrue(sticky.released.top.matches(nativeSticky.released.top))
        }
        print("BROWSER CHROME sticky release still uses a cover after settling: \(stickyCoverRemained)")
    }

    private struct ScreenEvidence {
        struct RGB: Equatable {
            let red: Int
            let green: Int
            let blue: Int

            func matches(_ other: RGB) -> Bool {
                abs(red - other.red) <= 4 && abs(green - other.green) <= 4 && abs(blue - other.blue) <= 4
            }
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
