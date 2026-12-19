import AppKit
import DotCore
@testable import Dot
import SwiftUI
import XCTest

/// Drives the offscreen renderer for the light windows.
///
/// The test is skipped unless `DOT_RENDER_UI_DIR` points at a directory: it
/// writes files, so it is a developer tool rather than part of the normal
/// suite.
@MainActor
final class UIPreviewTests: XCTestCase {
    /// The app's typeface, registered before the first window is drawn.
    ///
    /// The packaged app is covered by `ATSApplicationFontsPath`; a test bundle
    /// is not. Without this every PNG here would be the fallback, which looks
    /// plausible and is a different product: the renders exist to be looked at,
    /// so they have to be drawn in the face the app ships.
    override func setUp() {
        super.setUp()
        FontFixture.register()
        DotMotion.reducesMotionOverride = false
    }

    override func tearDown() {
        DotMotion.reducesMotionOverride = nil
        super.tearDown()
    }

    func testWelcomeAndAboutRenderToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the light windows.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderWelcomeAndAbout(to: directory)

        let expected: [(name: String, size: CGSize)] = [
            ("welcome.png", CGSize(width: 720, height: 560)),
            ("welcome-dark.png", CGSize(width: 720, height: 560)),
            ("welcome-connected.png", CGSize(width: 720, height: 560)),
            ("welcome-provider.png", CGSize(width: 720, height: 560)),
            ("welcome-provider-dark.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-hold.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-speak.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-paste.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-hold-dark.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-speak-dark.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-paste-dark.png", CGSize(width: 720, height: 560)),
            ("welcome-tour-hold-early.png", CGSize(width: 720, height: 560)),
            ("welcome-connected-dark.png", CGSize(width: 720, height: 560)),
        ]
        for entry in expected {
            let url = directory.appendingPathComponent(entry.name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(entry.name) was not written"
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(size, 10_240, "\(entry.name) is smaller than 10 KB")

            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(entry.name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, Int(entry.size.width) * 2, "\(entry.name) width")
            XCTAssertEqual(bitmap.pixelsHigh, Int(entry.size.height) * 2, "\(entry.name) height")
        }
    }

    /// Two moments of the tour must not render the same card.
    ///
    /// The tour is an animation; a screenshot of it proves nothing on its own,
    /// so this compares two captured frames of the same step. If the stage ever
    /// stops reading the clock, the two files become identical and this fails.
    func testTheTourDrawsADifferentFrameAtADifferentMoment() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the tour.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderWelcomeAndAbout(to: directory)

        let early = try Data(
            contentsOf: directory.appendingPathComponent("welcome-tour-hold-early.png")
        )
        let later = try Data(
            contentsOf: directory.appendingPathComponent("welcome-tour-hold.png")
        )
        XCTAssertNotEqual(
            early,
            later,
            "the tour drew the same frame at two different moments of the loop"
        )
    }

    func testSettingsRenderToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the settings window.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderSettings(to: directory)

        var names = [
            "settings-general.png",
            "settings-provider.png",
            "settings-provider-custom.png",
            "settings-shortcuts.png",
            "settings-appearance.png",
            "settings-about.png",
            "settings-general-dark.png",
            "settings-provider-dark.png",
            "settings-shortcuts-dark.png",
            "settings-appearance-dark.png",
            "settings-about-dark.png",
            "settings-provider-stored-endpoint.png",
            "settings-provider-azure.png",
            "settings-provider-connected.png",
            "settings-provider-connected-dark.png",
            "settings-provider-checking.png",
            "settings-provider-checking-dark.png",
            "settings-provider-verified.png",
            "settings-provider-verified-dark.png",
            "settings-provider-verified-with-restriction.png",
            "settings-provider-verified-with-restriction-dark.png",
            "settings-provider-rejected.png",
            "settings-provider-rejected-dark.png",
            "settings-provider-service-error.png",
            "settings-provider-service-error-dark.png",
            "settings-provider-unreachable.png",
            "settings-provider-unreachable-dark.png",
            "settings-provider-needs-setup.png",
            "settings-provider-needs-setup-dark.png",
            "settings-provider-not-saved.png",
            "settings-provider-not-saved-dark.png",
            "settings-provider-unavailable.png",
            "settings-provider-unavailable-dark.png",
            "settings-about-update-current.png",
            "settings-about-update-available.png",
            "settings-about-update-unreachable.png",
            "settings-about-state-idle.png",
            "settings-about-state-idle-dark.png",
            "settings-about-state-checking.png",
            "settings-about-state-checking-dark.png",
            "settings-about-state-current.png",
            "settings-about-state-current-dark.png",
            "settings-about-state-available.png",
            "settings-about-state-available-dark.png",
            "settings-about-state-unreachable.png",
            "settings-about-state-unreachable-dark.png",
            "settings-about-state-long-build.png",
            "settings-about-state-long-build-dark.png",
            "settings-about-state-long-combined.png",
            "settings-about-state-long-combined-dark.png",
            "settings-about-state-no-build.png",
            "settings-about-state-no-build-dark.png",
            "settings-assistant-tall.png",
            "settings-assistant-dark-tall.png",
            "settings-assistant-no-key-tall.png",
            "settings-assistant-no-key-dark-tall.png",
            "settings-assistant-custom-unfinished-tall.png",
            "settings-assistant-custom-unfinished-dark-tall.png",
            "settings-assistant-checking-tall.png",
            "settings-assistant-checking-dark-tall.png",
            "settings-assistant-connected-tall.png",
            "settings-assistant-connected-dark-tall.png",
            "settings-assistant-unreachable-tall.png",
            "settings-assistant-unreachable-dark-tall.png",
            "settings-assistant-xiaomi-tall.png",
            "settings-assistant-xiaomi-dark-tall.png",
            "settings-assistant-xiaomi-token-plan-tall.png",
            "settings-assistant-xiaomi-token-plan-dark-tall.png",
            "settings-assistant-opencode-go-tall.png",
            "settings-assistant-opencode-go-dark-tall.png",
            "settings-assistant-rewrite-tall.png",
            "settings-assistant-rewrite-dark-tall.png",
            "settings-assistant-off-tall.png",
            "settings-assistant-off-dark-tall.png",
            "settings-assistant-rewrite-concise-tall.png",
            "settings-assistant-rewrite-concise-dark-tall.png",
            "settings-assistant-rewrite-custom-tall.png",
            "settings-assistant-rewrite-custom-dark-tall.png",
            "settings-assistant-rewrite-deleted-tall.png",
            "settings-assistant-rewrite-deleted-dark-tall.png",
            "settings-assistant-rewrite-empty-tall.png",
            "settings-assistant-rewrite-empty-dark-tall.png",
        ]
        // Every engine has a page, and each page is drawn in both appearances.
        for preset in ProviderPreset.all {
            names.append("settings-provider-\(preset.id).png")
            names.append("settings-provider-\(preset.id)-dark.png")
        }
        // Each page again, tall enough to hold every card it has.
        let tall = ["general", "provider", "shortcuts", "appearance", "about"]
        for page in tall {
            names.append("settings-\(page)-tall.png")
            names.append("settings-\(page)-dark-tall.png")
        }
        for name in names {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(name) was not written"
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(size, 10_240, "\(name) is smaller than 10 KB")

            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, 1640, "\(name) width")
            let isTall = name.contains("-tall")
                || name.contains("settings-about-update")
                || name.contains("settings-provider-connected")
            // 1180 points at the render's two-times scale. The styles card is
            // the tallest card on the page, and every assistant render is drawn
            // in a window that holds all of it: a render cut at the fold cannot
            // show the field the card is about.
            let expectedHeight = isTall ? 2360 : 1200
            XCTAssertEqual(bitmap.pixelsHigh, expectedHeight, "\(name) height")
        }

        // The plate and the cropped disc are measured where they were drawn,
        // in the 820 by 600 About render. Both values are fixed in both
        // appearances, so the light window stands in for the pair.
        let about = try bitmap(
            in: directory.appendingPathComponent("settings-about.png")
        )
        let plateInk = srgb(AboutDialInk.plate)
        let discInk = srgb(AboutDialInk.disc)
        let platePixel = about.rawPixel(x: 700, y: 200)
        XCTAssertEqual(platePixel.0, plateInk.0, accuracy: 3, "the plate fill is not the token")
        XCTAssertEqual(platePixel.1, plateInk.1, accuracy: 3, "the plate fill is not the token")
        XCTAssertEqual(platePixel.2, plateInk.2, accuracy: 3, "the plate fill is not the token")
        let discPixel = about.rawPixel(x: 1_533, y: 213)
        XCTAssertEqual(discPixel.0, discInk.0, accuracy: 5, "the disc is not the token")
        XCTAssertEqual(discPixel.1, discInk.1, accuracy: 5, "the disc is not the token")
        XCTAssertEqual(discPixel.2, discInk.2, accuracy: 5, "the disc is not the token")
        let dark = try bitmap(in: directory.appendingPathComponent("settings-about-dark.png"))
        XCTAssertEqual(dark.rawPixel(x: 700, y: 200).0, plateInk.0, accuracy: 3, "dark plate fill")
        XCTAssertEqual(dark.rawPixel(x: 1_533, y: 213).0, discInk.0, accuracy: 5, "dark disc")

        XCTAssertGreaterThanOrEqual(
            contrast(srgb(AboutDialInk.status), plateInk),
            4.5,
            "the 11 pt status has less than 4.5 to one against the plate"
        )
        XCTAssertGreaterThanOrEqual(
            contrast(srgb(AboutDialInk.value), plateInk),
            4.5,
            "the 12 pt colophon value has less than 4.5 to one against the plate"
        )
        XCTAssertGreaterThanOrEqual(
            contrast(srgb(AboutDialInk.buttonEdge), plateInk),
            3,
            "the update control's outline has less than 3 to one against the plate"
        )

        // The matrix samples are settled states from one mounted host each.
        // The disc never moves; the patch is read at the pointer and away from
        // it, and the tracking region is the whole plate.
        let frameText = try String(
            contentsOf: directory.appendingPathComponent("about-mark-frames.txt"),
            encoding: .utf8
        )
        var frameRows: [String: [String]] = [:]
        for row in frameText.split(separator: "\n") {
            let parts = row.split(separator: " ").map(String.init)
            if parts.count >= 2 { frameRows[parts[0]] = parts }
        }
        func values(_ name: String, after label: String, count: Int) throws -> [Double] {
            guard let parts = frameRows[name] else {
                XCTFail("\(name) was not logged")
                return []
            }
            guard let at = parts.firstIndex(of: label) else {
                XCTFail("\(name) has no \(label) sample")
                return []
            }
            let found = parts[(at + 1)...].prefix(count).compactMap(Double.init)
            guard found.count == count else {
                XCTFail("\(name) \(label) logged \(found.count) values, not \(count)")
                return []
            }
            return found
        }
        func pixels(_ name: String, after label: String) throws -> (Int, Int, Int) {
            let v = try values(name, after: label, count: 3)
            return (Int(v[0]), Int(v[1]), Int(v[2]))
        }
        func bitmapPixel(_ point: CGPoint, in bitmap: NSBitmapImageRep) -> (Int, Int, Int) {
            bitmap.rawPixel(
                x: Int((point.x * 2).rounded()),
                y: Int((point.y * 2).rounded())
            )
        }
        func pointer(_ name: String) -> CGPoint? {
            guard let parts = frameRows[name],
                  let at = parts.firstIndex(of: "pointer"),
                  parts.count > at + 1
            else { return nil }
            let token = parts[at + 1]
            if token == "none" { return nil }
            guard parts.count > at + 2,
                  let x = Double(token),
                  let y = Double(parts[at + 2])
            else { return nil }
            return CGPoint(x: x, y: y)
        }
        let markNames = [
            "about-mark-rest",
            "about-mark-engaged",
            "about-mark-retarget",
            "about-mark-exit-settled",
            "about-mark-return-settled",
        ]
        var discFrames: [String: [Double]] = [:]
        var actualFrames: [String: [Double]] = [:]
        for name in markNames {
            XCTAssertEqual(frameRows[name]?[1], "kind=state-settled", "\(name) is not a settled state")
            let plate = try values(name, after: "plate", count: 4)
            let disc = try values(name, after: "disc", count: 4)
            let actual = try values(name, after: "actual", count: 4)
            let region = try values(name, after: "region", count: 4)
            discFrames[name] = disc
            actualFrames[name] = actual
            XCTAssertEqual(region[0], plate[0], accuracy: 0.1, "\(name) tracking origin x")
            XCTAssertEqual(region[1], plate[1], accuracy: 0.1, "\(name) tracking origin y")
            XCTAssertEqual(region[2], plate[2], accuracy: 0.1, "\(name) tracking width")
            XCTAssertEqual(region[3], plate[3], accuracy: 0.1, "\(name) tracking height")

            let patch = try pixels(name, after: "patch")
            let far = try pixels(name, after: "far")
            if pointer(name) == nil {
                XCTAssertLessThan(patch.0, 60, "\(name) drew a patch with no pointer")
            } else {
                XCTAssertGreaterThan(patch.0, 90, "\(name) patch centre is not lit")
                XCTAssertGreaterThan(patch.1, 80, "\(name) patch centre is not lit")
                XCTAssertLessThan(far.0, 60, "\(name) patch reaches the far point")
            }

            let bitmap = try bitmap(in: directory.appendingPathComponent("\(name).png"))
            let centre = bitmapPixel(
                CGPoint(x: actual[0] + actual[2] / 2, y: actual[1] + actual[3] / 2),
                in: bitmap
            )
            XCTAssertEqual(centre.0, discInk.0, accuracy: 5, "\(name) disc centre pixel")
            XCTAssertEqual(centre.1, discInk.1, accuracy: 5, "\(name) disc centre pixel")
            XCTAssertEqual(centre.2, discInk.2, accuracy: 5, "\(name) disc centre pixel")
            let inner = bitmapPixel(
                CGPoint(
                    x: actual[0] + actual[2] / 2 - 8,
                    y: actual[1] + actual[3] / 2
                ),
                in: bitmap
            )
            XCTAssertEqual(inner.0, discInk.0, accuracy: 5, "\(name) inner disc pixel")
            XCTAssertEqual(inner.1, discInk.1, accuracy: 5, "\(name) inner disc pixel")
            XCTAssertEqual(inner.2, discInk.2, accuracy: 5, "\(name) inner disc pixel")
            let outside = bitmapPixel(
                CGPoint(x: actual[0] - 4, y: actual[1] + actual[3] / 2),
                in: bitmap
            )
            XCTAssertLessThan(
                outside.0,
                200,
                "\(name) the disc did not clip the matrix just outside it"
            )
            if pointer(name) == nil {
                XCTAssertEqual(outside.0, plateInk.0, accuracy: 3, "\(name) pixel outside the disc")
                XCTAssertEqual(outside.1, plateInk.1, accuracy: 3, "\(name) pixel outside the disc")
                XCTAssertEqual(outside.2, plateInk.2, accuracy: 3, "\(name) pixel outside the disc")
            }
        }
        if let rest = discFrames["about-mark-rest"] {
            for name in markNames.dropFirst() {
                guard let frame = discFrames[name] else { continue }
                XCTAssertEqual(frame[0], rest[0], accuracy: 0.6, "\(name) layout disc x")
                XCTAssertEqual(frame[1], rest[1], accuracy: 0.6, "\(name) layout disc y")
            }
        }
        if let rest = actualFrames["about-mark-rest"] {
            for name in markNames.dropFirst() {
                guard let frame = actualFrames[name] else { continue }
                XCTAssertEqual(frame[0], rest[0], accuracy: 1.0, "\(name) rendered disc x")
                XCTAssertEqual(frame[1], rest[1], accuracy: 1.0, "\(name) rendered disc y")
            }
        }
        let restFill = try pixels("about-control-rest", after: "fill")
        let enabledFill = try pixels("about-control-enabled-highlight", after: "fill")
        let disabledFill = try pixels("about-control-disabled-highlight", after: "fill")
        XCTAssertEqual(disabledFill.0, restFill.0, accuracy: 2, "disabled control took the highlight")
        XCTAssertEqual(disabledFill.1, restFill.1, accuracy: 2, "disabled control took the highlight")
        XCTAssertEqual(disabledFill.2, restFill.2, accuracy: 2, "disabled control took the highlight")
        XCTAssertGreaterThanOrEqual(enabledFill.0 - restFill.0, 5, "enabled highlight was not visible")
        XCTAssertGreaterThanOrEqual(enabledFill.1 - restFill.1, 5, "enabled highlight was not visible")
        for name in markNames + [
            "about-control-rest",
            "about-control-enabled-highlight",
            "about-control-disabled-highlight",
        ] {
            let url = directory.appendingPathComponent("\(name).png")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(name) was not written")
            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, 1_130, "\(name) width")
            XCTAssertEqual(bitmap.pixelsHigh, 1_200, "\(name) height")
        }

        for suffix in ["", "-dark"] {
            let current = try Data(
                contentsOf: directory.appendingPathComponent("settings-about-state-current\(suffix).png")
            )
            let noBuild = try Data(
                contentsOf: directory.appendingPathComponent("settings-about-state-no-build\(suffix).png")
            )
            XCTAssertNotEqual(
                current,
                noBuild,
                "the no-build render for \(suffix.isEmpty ? "light" : "dark") is the current build"
            )
        }

        // A page with nothing set up is one card: the service, its key and the
        // status. Model and Rewrite are settings for a service that cannot be
        // used yet, so nothing may be drawn below the Service card.
        let notSetUp = try lastInkRow(in: directory.appendingPathComponent("settings-assistant-no-key-tall.png"))
        XCTAssertLessThan(
            notSetUp,
            1_000,
            "the not-set-up page drew a card below the Service card, which is where Model and Rewrite would be"
        )
        let sharedKey = try lastInkRow(in: directory.appendingPathComponent("settings-assistant-tall.png"))
        XCTAssertLessThan(sharedKey, 1_000, "a stored speech key is not a set-up assistant")
        // The reported record: a custom endpoint with no address. Its card names
        // the service, so it is one card of setup rows and nothing below it.
        let custom = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-custom-unfinished-tall.png")
        )
        XCTAssertLessThan(
            custom,
            1_000,
            "the unfinished custom endpoint drew a ready section below its setup card"
        )
        let connected = try lastInkRow(in: directory.appendingPathComponent("settings-assistant-connected-tall.png"))
        XCTAssertGreaterThan(
            connected,
            1_600,
            "a set-up page draws its Model and Styles sections"
        )

        // The master switch is the only card on a page with rewriting off.
        let off = try lastInkRow(in: directory.appendingPathComponent("settings-assistant-off-tall.png"))
        XCTAssertLessThan(off, 400, "a page with rewriting off drew a card below its switch")

        // Every style draws its own prompt editor under its switch: the agent
        // prompt one with the rules its template asks for, and the others with
        // their own instruction.
        let promptCard = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-rewrite-tall.png")
        )
        XCTAssertGreaterThan(
            promptCard,
            1_500,
            "the agent prompt card did not draw its prompt editor"
        )
        let conciseCard = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-rewrite-concise-tall.png")
        )
        XCTAssertGreaterThan(
            conciseCard,
            1_400,
            "the concise style drew no prompt editor"
        )
        let customCard = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-rewrite-custom-tall.png")
        )
        XCTAssertGreaterThan(
            customCard,
            1_300,
            "the custom style drew neither its name row nor its instruction field"
        )
        // The removed styles are gone from the row, and the card keeps the row
        // that puts them back.
        let deletedCard = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-rewrite-deleted-tall.png")
        )
        XCTAssertGreaterThan(
            deletedCard,
            1_100,
            "the card with two styles removed drew neither a style nor the restore row"
        )
        let emptyCard = try lastInkRow(
            in: directory.appendingPathComponent("settings-assistant-rewrite-empty-tall.png")
        )
        XCTAssertGreaterThan(
            emptyCard,
            500,
            "the card with every style removed drew neither its message nor the restore row"
        )
    }

    /// The dark About plate is the only place the mark may draw. Its circle
    /// continues past the plate on the top and right, so an overlay applied
    /// after the clip would leave disc ink outside the plate. The plate frame
    /// is measured from the full dark render itself, and the same disc-ink
    /// tolerance used by the existing render assertions is applied to three
    /// points: above, right and still inside.
    func testTheDarkAboutPlateClipsTheDiscToItsOwnFrame() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to check the dark About plate.")
        }
        let directory = URL(fileURLWithPath: value, isDirectory: true)
        let bitmap = try bitmap(in: directory.appendingPathComponent("settings-about-dark.png"))
        let plateInk = srgb(AboutDialInk.plate)
        let discInk = srgb(AboutDialInk.disc)

        func isPlate(_ sample: (Int, Int, Int)) -> Bool {
            abs(sample.0 - plateInk.0) <= 2
                && abs(sample.1 - plateInk.1) <= 2
                && abs(sample.2 - plateInk.2) <= 2
        }
        var minX = 0
        var maxX = 0
        for y in stride(from: 200, through: 400, by: 4) {
            let row = (400..<1_640).filter { isPlate(bitmap.rawPixel(x: $0, y: y)) }
            guard row.count > 900, let first = row.first, let last = row.last else { continue }
            if last - first > maxX - minX {
                minX = first
                maxX = last
            }
        }
        XCTAssertGreaterThan(maxX - minX, 1_000, "the dark plate row was not found in the render")
        var minY = 0
        var maxY = 0
        for columnX in stride(from: minX + 40, through: maxX - 40, by: 20) {
            let column = (120..<480).filter { isPlate(bitmap.rawPixel(x: columnX, y: $0)) }
            guard let first = column.first, let last = column.last else { continue }
            if last - first > maxY - minY {
                minY = first
                maxY = last
            }
        }
        XCTAssertGreaterThan(maxY - minY, 200, "the dark plate column was not found in the render")
        let plate = CGRect(
            x: Double(minX) / 2,
            y: Double(minY) / 2,
            width: Double(maxX - minX + 1) / 2,
            height: Double(maxY - minY + 1) / 2
        )
        XCTAssertGreaterThan(plate.width, 550, "the measured plate is too narrow")

        let centreX = plate.maxX - 25.5
        let centreY = plate.minY + 25.5
        let above = CGPoint(x: centreX, y: plate.minY - 4)
        let right = CGPoint(x: plate.maxX + 4, y: centreY)
        let interior = CGPoint(x: plate.maxX - 12, y: plate.minY + 18)
        func isDisc(_ sample: (Int, Int, Int)) -> Bool {
            abs(sample.0 - discInk.0) <= 5
                && abs(sample.1 - discInk.1) <= 5
                && abs(sample.2 - discInk.2) <= 5
        }
        func pixel(at point: CGPoint) -> (Int, Int, Int) {
            bitmap.rawPixel(x: Int((point.x * 2).rounded()), y: Int((point.y * 2).rounded()))
        }
        XCTAssertFalse(isDisc(pixel(at: above)), "the dark disc drew above the clipped plate")
        XCTAssertFalse(isDisc(pixel(at: right)), "the dark disc drew right of the clipped plate")
        XCTAssertTrue(isDisc(pixel(at: interior)), "the dark disc is missing inside the plate")
    }

    func testSettingsWithoutProfileRenderToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the empty microphone state.")
        }
        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderSettingsWithoutProfile(to: directory)
        for name in ["settings-general-no-profile.png", "settings-general-no-profile-dark.png"] {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(name) was not written")
            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, 1640, "\(name) width")
            XCTAssertEqual(bitmap.pixelsHigh, 2360, "\(name) height")
        }
    }

    /// The rewrite card, whose chip row is sized against the face's width.
    ///
    /// The chips are the one part of the interface whose width the typeface
    /// decides: a face a few percent wider pushes the row past the card's edge
    /// and the last style can only be reached by scrolling. The card is drawn
    /// through the same offscreen renderer as the island, in both appearances,
    /// so the row can be looked at rather than inferred from a measurement.
    func testTheRewriteCardRendersItsChipRow() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the rewrite card.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let states: [(state: HUDPreview.State, name: String)] = [
            (.rewriteLongLabels, "hud-rewrite-chips"),
            (.rewriteTwoVersions, "hud-rewrite-versions"),
            (.rewriteRunning, "hud-rewrite-running"),
        ]
        for entry in states {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let suffix = scheme == .dark ? "-dark" : ""
                let image = try HUDPreview.render(state: entry.state, scheme: scheme)
                let data = try XCTUnwrap(
                    image.representation(using: .png, properties: [:]),
                    "the rewrite card could not be encoded"
                )
                try data.write(
                    to: directory.appendingPathComponent("\(entry.name)\(suffix).png"),
                    options: .atomic
                )
                XCTAssertGreaterThan(data.count, 10_240, "\(entry.name)\(suffix).png is too small")
            }
        }
    }

    /// The note strip that takes the chip row's place, on both materials.
    ///
    /// The states are one card with a different row under the body: the chips,
    /// the refusal the owner saw, a refusal whose sentence fills the card's 240
    /// characters without a retry and again with one, a service that was never
    /// reached with its retry, and the information note an inline edit leaves.
    /// Each is drawn on Black and on Glass, where the strip lays a wash under
    /// its tint, and every picture is the same card height because a note never
    /// resizes the card.
    ///
    /// The text each note puts in the strip is the fitted string, so the render
    /// asserts it fits the strip's budget in the note's own face and carries at
    /// most one ellipsis: a sentence that was cut by measurement and then cut
    /// again by the view would show two.
    func testTheRewriteNoteStripRendersOnBothMaterials() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the rewrite note strip.")
        }
        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for state in [HUDPreview.State.rewriteRefusedLong, .rewriteRetryLong] {
            let note = HUDPreview.makeModel(state: state).rewrite?.note ?? ""
            XCTAssertEqual(note.count, 240, "\(state) states fewer than the card's full bound")
            XCTAssertEqual(
                note.filter { $0 == "…" }.count,
                1,
                "\(state) carries \(note.filter { $0 == "…" }.count) ellipses before the strip fits it"
            )
        }
        let states: [(state: HUDPreview.State, name: String)] = [
            (.rewriteOffered, "hud-rewrite-chips"),
            (.rewriteRefused, "hud-rewrite-refused"),
            (.rewriteRefusedLong, "hud-rewrite-refused-long"),
            (.rewriteRetryLong, "hud-rewrite-retry-long"),
            (.rewriteUnreachable, "hud-rewrite-unreachable"),
            (.rewriteRebase, "hud-rewrite-rebase"),
        ]
        let font = DotType.nsFont(HUDRewriteLayout.noteFontSize, .regular)
        var sizes: [String: (width: Int, height: Int)] = [:]
        for entry in states {
            let card = HUDPreview.makeModel(state: entry.state).rewrite
            if let note = card?.note {
                let showsRetry = card?.noteRetryStyleID != nil
                let fitted = RewriteNoteFit.fitted(note, showsRetry: showsRetry)
                let budget = HUDRewriteLayout.noteTextWidth(showsRetry: showsRetry)
                let width = (fitted as NSString)
                    .size(withAttributes: [.font: font]).width
                print(
                    "strip note \(entry.name): \(fitted.count) of \(note.count) characters, "
                        + "\(width) pt of \(budget) pt (retry: \(showsRetry))"
                )
                XCTAssertLessThanOrEqual(
                    width,
                    budget,
                    "\(entry.name) draws a note wider than the strip: \(width) of \(budget) pt"
                )
                XCTAssertEqual(
                    fitted.filter { $0 == "…" }.count,
                    note.contains("…") ? 1 : 0,
                    "\(entry.name) draws more than one ellipsis: \(fitted)"
                )
            }
            for material in [HUDMaterial.black, .glass] {
                let suffix = material == .glass ? "-glass" : "-black"
                let name = "\(entry.name)\(suffix)"
                let image = try HUDPreview.render(state: entry.state, material: material)
                let data = try XCTUnwrap(
                    image.representation(using: .png, properties: [:]),
                    "\(name) could not be encoded"
                )
                try data.write(
                    to: directory.appendingPathComponent("\(name).png"),
                    options: .atomic
                )
                sizes[name] = (image.pixelsWide, image.pixelsHigh)
                XCTAssertGreaterThan(data.count, 10_240, "\(name).png is too small")
            }
        }
        let heights = Set(sizes.values.map(\.height))
        XCTAssertEqual(
            heights.count,
            1,
            "a note changed the card's height: \(sizes)"
        )
        let widths = Set(sizes.values.map(\.width))
        XCTAssertEqual(widths.count, 1, "a note changed the card's width: \(sizes)")
    }

    /// The note strip on Glass, composited by the window server.
    ///
    /// `HUDPreview.render` draws the card into a bitmap with no window behind
    /// it, so the system's Liquid Glass material has nothing to sample and the
    /// Glass card comes out as its own black shape. The strip's black wash only
    /// means anything over the material, so these pictures are taken through an
    /// offscreen window over a patterned backdrop, the way the glass tests take
    /// theirs.
    ///
    /// Every state is the same card with a different row under the body, so the
    /// card is the same size in all six. Each picture is held to that: the card
    /// is found in the capture by comparing it with the bare backdrop, and the
    /// box it occupies has to be the card's own frame in the canvas. A capture
    /// the window server returned shifted, or a card a note moved, fails here
    /// rather than being written out as evidence.
    func testTheRewriteNoteStripRendersOnCompositedGlass() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the rewrite note strip on Glass.")
        }
        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let states: [(state: HUDPreview.State, name: String)] = [
            (.rewriteOffered, "hud-rewrite-chips-glass-live"),
            (.rewriteRefused, "hud-rewrite-refused-glass-live"),
            (.rewriteRefusedLong, "hud-rewrite-refused-long-glass-live"),
            (.rewriteRetryLong, "hud-rewrite-retry-long-glass-live"),
            (.rewriteUnreachable, "hud-rewrite-unreachable-glass-live"),
            (.rewriteRebase, "hud-rewrite-rebase-glass-live"),
        ]
        let margin: CGFloat = 24
        let models = states.map { entry -> (name: String, model: HUDModel) in
            let model = HUDPreview.makeModel(state: entry.state)
            model.material = .glass
            return (entry.name, model)
        }
        let size = try XCTUnwrap(models.first?.model.cardSize, "no states to render")
        for entry in models {
            XCTAssertEqual(entry.model.cardSize.width, size.width, accuracy: 0.001, "\(entry.name) card width")
            XCTAssertEqual(entry.model.cardSize.height, size.height, accuracy: 0.001, "\(entry.name) card height")
        }
        let canvas = CGSize(
            width: size.width + 2 * margin,
            height: size.height + 2 * margin
        )
        let bare: WindowCapture.Pixels = try {
            let window = WindowCapture.show(
                GlassBackdrop.colour.frame(width: canvas.width, height: canvas.height),
                size: canvas
            )
            defer { WindowCapture.hide(window) }
            return try XCTUnwrap(
                WindowCapture.capture(window),
                "the window server returned no picture of the bare backdrop"
            )
        }()
        for entry in models {
            let view = ZStack {
                GlassBackdrop.colour
                HUDView(
                    model: entry.model,
                    showsShadow: false,
                    animated: false,
                    actions: HUDPreview.previewActions
                )
                .frame(width: size.width, height: size.height)
            }
            .frame(width: canvas.width, height: canvas.height)
            let window = WindowCapture.show(view, size: canvas)
            defer { WindowCapture.hide(window) }
            let windowFrame = window.frame
            let picture = try XCTUnwrap(
                WindowCapture.capture(window),
                "the window server returned no picture of \(entry.name)"
            )
            try WindowCapture.requireUsableCapture(picture, requiresContent: true)
            let measured = try XCTUnwrap(
                WindowCapture.changedBounds(picture, bare),
                "\(entry.name) drew no card over the backdrop"
            )
            let expected = WindowCapture.Rect.points(
                CGRect(x: margin, y: margin, width: size.width, height: size.height),
                scaleX: CGFloat(picture.width) / canvas.width,
                scaleY: CGFloat(picture.height) / canvas.height
            )
            print(
                "glass-live frame \(entry.name): window at (\(windowFrame.origin.x), "
                    + "\(windowFrame.origin.y)) \(Int(windowFrame.width))x\(Int(windowFrame.height)) pt, "
                    + "canvas \(Int(canvas.width))x\(Int(canvas.height)) pt, "
                    + "capture \(picture.width)x\(picture.height) px, "
                    + "card drawn (\(measured.x), \(measured.y), \(measured.width), \(measured.height)) px, "
                    + "expected (\(expected.x), \(expected.y), \(expected.width), \(expected.height)) px"
            )
            for (axis, drawn, wanted) in [
                ("x", measured.x, expected.x),
                ("y", measured.y, expected.y),
                ("width", measured.width, expected.width),
                ("height", measured.height, expected.height),
            ] {
                XCTAssertLessThanOrEqual(
                    abs(drawn - wanted),
                    3,
                    "\(entry.name) card \(axis) is \(drawn) px in the capture where the layout puts it at \(wanted) px"
                )
            }
            XCTAssertTrue(
                WindowCapture.write(
                    picture,
                    to: directory.appendingPathComponent("\(entry.name).png")
                ),
                "\(entry.name).png was not written"
            )
            print(
                "glass render \(entry.name): \(picture.width)x\(picture.height) px "
                    + "for a \(Int(canvas.width))x\(Int(canvas.height)) pt canvas"
            )
        }
    }

    private func bitmap(in url: URL) throws -> NSBitmapImageRep {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(NSBitmapImageRep(data: data), "\(url.lastPathComponent) is not a PNG")
    }

    /// The production colour token resolved to sRGB bytes, so the contrast
    /// checks read the values the app draws rather than a second copy.
    private func srgb(_ colour: Color) -> (Int, Int, Int) {
        let resolved = NSColor(colour).usingColorSpace(.sRGB) ?? NSColor.black
        return (
            Int((resolved.redComponent * 255).rounded()),
            Int((resolved.greenComponent * 255).rounded()),
            Int((resolved.blueComponent * 255).rounded())
        )
    }

    /// The WCAG contrast between two sRGB colours, for the small type on the
    /// dial plate.
    private func contrast(_ first: (Int, Int, Int), _ second: (Int, Int, Int)) -> Double {
        func channel(_ value: Int) -> Double {
            let s = Double(value) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        func luminance(_ colour: (Int, Int, Int)) -> Double {
            0.2126 * channel(colour.0) + 0.7152 * channel(colour.1) + 0.0722 * channel(colour.2)
        }
        let light = max(luminance(first), luminance(second))
        let dark = min(luminance(first), luminance(second))
        return (light + 0.05) / (dark + 0.05)
    }

    /// The last row of a settings render that carries anything but the page's
    /// own background.
    ///
    /// The background is sampled beside the card on every row, so the page's
    /// gradient never reads as ink. The value is the bottom of the last card:
    /// a page of one card ends under the status row, a configured page ends
    /// under the Rewrite section.
    ///
    /// - Parameter url: the render.
    /// - Returns: the row, in device pixels.
    private func lastInkRow(in url: URL) throws -> Int {
        let data = try Data(contentsOf: url)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(url.lastPathComponent) is not a PNG")
        // The card's content spans these columns at two times scale, and the
        // page's background is clear beside the card's trailing edge.
        let contentLeft = 486
        let contentRight = 1_551
        let backgroundColumn = 1_600
        func colour(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
            else { return (0, 0, 0) }
            return (
                Int(colour.redComponent * 255),
                Int(colour.greenComponent * 255),
                Int(colour.blueComponent * 255)
            )
        }
        func distance(_ first: (Int, Int, Int), _ second: (Int, Int, Int)) -> Int {
            max(abs(first.0 - second.0), max(abs(first.1 - second.1), abs(first.2 - second.2)))
        }
        var last: Int?
        for y in 120 ..< (bitmap.pixelsHigh - 20) {
            let background = colour(backgroundColumn, y)
            let ink = stride(from: contentLeft, through: contentRight, by: 8).contains { x in
                distance(colour(x, y), background) > 10
            }
            if ink { last = y }
        }
        return try XCTUnwrap(last, "\(url.lastPathComponent) is blank")
    }

    /// The island, in the states the transcript change touches.
    ///
    /// The card is dark in both appearances; the scheme is what the system draws
    /// the scroller and the rest of its chrome in, so both are rendered.
    func testIslandRendersToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the island.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderHUDStates(to: directory)

        let inset = Int(HUD.shadowPadding * 2)
        let long = HUD.transcriptSize(text: HUDPreview.longTranscript)
        let short = HUD.transcriptSize(text: HUDPreview.transcript)
        let transcribing = CGSize(
            width: HUDState.recordingWidth,
            height: HUDState.recordingHeight
        )
        let expected: [(name: String, size: CGSize)] = [
            ("hud-live.png", HUDState.liveCard.size),
            ("hud-live-dark.png", HUDState.liveCard.size),
            ("hud-transcript.png", short),
            ("hud-transcript-dark.png", short),
            ("hud-transcript-long.png", long),
            ("hud-transcript-long-dark.png", long),
            ("hud-transcribing.png", transcribing),
            ("hud-transcribing-dark.png", transcribing),
        ]
        for entry in expected {
            let url = directory.appendingPathComponent(entry.name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(entry.name) was not written"
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(size, 10_240, "\(entry.name) is smaller than 10 KB")

            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(entry.name) is not a PNG")
            XCTAssertEqual(
                bitmap.pixelsWide,
                Int(entry.size.width) * 2 + inset * 2,
                "\(entry.name) width"
            )
            XCTAssertEqual(
                bitmap.pixelsHigh,
                Int(entry.size.height) * 2 + inset * 2,
                "\(entry.name) height"
            )
        }
    }

    /// The menu bar mark is the plate, and it moves.
    ///
    /// Two things are easy to lose here: the glyph drifting back into a bitmap
    /// of the dot, and the breath becoming a still image. The first is what the
    /// sheet is for; the second is what the two phases prove.
    func testTheMenuGlyphRendersItsPlateAndMoves() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the menu bar mark.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderMenuGlyph(to: directory)

        let url = directory.appendingPathComponent("menu-glyph.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "menu-glyph.png")
        let data = try Data(contentsOf: url)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "not a PNG")
        XCTAssertEqual(bitmap.pixelsWide, Int(UIPreview.menuGlyphSize.width) * 2)
        XCTAssertEqual(bitmap.pixelsHigh, Int(UIPreview.menuGlyphSize.height) * 2)

        let still = try XCTUnwrap(MenuGlyph.image(phase: 0).tiffRepresentation)
        let breathed = try XCTUnwrap(MenuGlyph.image(phase: 0.5).tiffRepresentation)
        XCTAssertNotEqual(still, breathed, "the glyph drew the same frame twice")
    }

    /// The palette, in the four states it can be summoned in.
    ///
    /// It had no render at all: the one surface a person opens mid-sentence was
    /// the only window nobody had looked at.
    func testPaletteRendersToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the palette.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderPalette(to: directory)

        let names = [
            "palette.png",
            "palette-search.png",
            "palette-empty.png",
            "palette-no-matches.png",
            "palette-dark.png",
        ]
        let size = PaletteController.panelSize
        for name in names {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(name) was not written"
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let bytes = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(bytes, 10_240, "\(name) is smaller than 10 KB")

            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, Int(size.width) * 2, "\(name) width")
            XCTAssertEqual(bitmap.pixelsHigh, Int(size.height) * 2, "\(name) height")
        }
    }

    func testHistoryRenderToPNGs() throws {
        guard let value = DotMigration.environment("RENDER_UI_DIR"),
              !value.isEmpty
        else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to render the history window.")
        }

        let directory = URL(fileURLWithPath: value, isDirectory: true)
        try UIPreview.renderHistory(to: directory)

        let names = [
            "history.png",
            "history-empty.png",
            "history-search.png",
            "history-no-matches.png",
            "history-dark.png",
        ]
        for name in names {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: url.path),
                "\(name) was not written"
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = try XCTUnwrap(attributes[.size] as? Int)
            XCTAssertGreaterThan(size, 10_240, "\(name) is smaller than 10 KB")

            let data = try Data(contentsOf: url)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), "\(name) is not a PNG")
            XCTAssertEqual(bitmap.pixelsWide, 1240, "\(name) width")
            XCTAssertEqual(bitmap.pixelsHigh, 1120, "\(name) height")
        }
    }
}

private extension NSBitmapImageRep {
    /// The bytes the offscreen renderer wrote, before ColorSync applies the
    /// PNG's calibrated profile. SwiftUI's sRGB colour is stored as the same
    /// numbers; converting with `usingColorSpace(.sRGB)` would report a second
    /// profile conversion (36,33,30 becomes 48,44,40 here) and measure the
    /// pipeline rather than the plate. This reader is local to the About
    /// assertions so the shared ink-row measurement stays as it was.
    func rawPixel(x: Int, y: Int) -> (Int, Int, Int) {
        guard let colour = colorAt(x: x, y: y) else {
            return (0, 0, 0)
        }
        return (
            Int(colour.redComponent * 255),
            Int(colour.greenComponent * 255),
            Int(colour.blueComponent * 255)
        )
    }
}
