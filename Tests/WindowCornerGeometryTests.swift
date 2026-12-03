import CoreGraphics

@main
struct WindowCornerGeometryTests {
    static func main() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let workArea = CGRect(x: 0, y: 48, width: 1440, height: 820)
        let window = CGRect(x: 400, y: -10, width: 1080, height: 680)
        let visible = WindowCornerGeometry.appKitRect(window, originY: main.maxY).intersection(workArea)
        checkCorner(visible, at: CGPoint(x: 1400, y: 855)) // Raw top and right edges are clipped.
        precondition(WindowCornerGeometry.hotZone(visible: visible)?.contains(CGPoint(x: 900, y: 855)) == false)

        let upperLeftMonitor = CGRect(x: -1200, y: 900, width: 1200, height: 720)
        let external = CGRect(x: -880, y: -720, width: 650, height: 550)
        let externalVisible = WindowCornerGeometry.appKitRect(external, originY: main.maxY).intersection(upperLeftMonitor)
        let externalCursor = CGPoint(x: -242, y: 1608)
        checkCorner(externalVisible, at: externalCursor)
        precondition(WindowCornerGeometry.quartzPoint(externalCursor, originY: main.maxY) == CGPoint(x: -242, y: -708))

        let clippedToSliver = CGRect(x: 20, y: 800, width: 42, height: 45)
        precondition(WindowCornerGeometry.hotZone(visible: clippedToSliver) == nil)
        precondition(WindowCornerGeometry.chipFrames(visible: .null, cursor: .zero).isEmpty)
        print("Window corner geometry tests passed")
    }

    private static func checkCorner(_ visible: CGRect, at cursor: CGPoint) {
        guard let corner = WindowCornerGeometry.hotZone(visible: visible), corner.contains(cursor) else {
            preconditionFailure("Expected a hover target at the visible corner")
        }
        let chips = WindowCornerGeometry.chipFrames(visible: visible, cursor: cursor)
        precondition(!chips.isEmpty)
        for chip in chips {
            precondition(visible.contains(chip))
            precondition(WindowCornerGeometry.probePoints(chip).allSatisfy { chip.contains($0) })
            let approach = WindowCornerGeometry.approach(corner: corner, chip: chip)
            precondition(approach.contains(chip) && approach.contains(cursor))
        }
    }
}
