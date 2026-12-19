import CoreGraphics
import Foundation

// Title-bar drag (Tally/Core/TitleBarDragGeometry.swift + Tally/MenuBar/TitleBarDragWindow.swift).
// Expected values are hand-computed literals, never derived with the code under test.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL"): \(name)")
    if !condition { failures += 1 }
}

// 1. The strip. A 480x300 window whose content starts 28pt below the top (contentTop 272).
let size = CGSize(width: 480, height: 300)
func inStrip(_ x: CGFloat, _ y: CGFloat, excluded: [CGRect] = [], markers: TitleBarDrag.Markers? = nil) -> Bool {
    TitleBarDrag.startsDrag(point: CGPoint(x: x, y: y), windowSize: size, contentTop: 272,
                            excluded: excluded, markers: markers)
}
check("a press in the middle of the strip starts a drag", inStrip(240, 286))
check("the top edge of the content is not the strip (y = contentTop)", !inStrip(240, 272))
check("a hair above it is", inStrip(240, 272.001))
check("the window's top edge is the strip (y = height)", inStrip(240, 300))
check("a hair above the window is not", !inStrip(240, 300.001))
check("the left edge is in (x = 0)", inStrip(0, 286))
check("a hair left of it is not", !inStrip(-0.001, 286))
check("the right edge is out (x = width)", !inStrip(480, 286))
check("a hair inside it is in", inStrip(479.999, 286))
check("the content below the strip is never a grab", !inStrip(240, 100))

// 2. The standard buttons win over the strip they sit in.
let close = CGRect(x: 12, y: 278, width: 14, height: 14)
check("a press on a traffic light is not a drag", !inStrip(19, 285, excluded: [close]))
check("the pixel just past its right edge is", inStrip(26, 285, excluded: [close]))
check("…and just above it", inStrip(19, 292, excluded: [close]))

// 3. A strip that holds controls (the dashboard header): grab areas minus tap areas.
let markers = TitleBarDrag.Markers(grab: [CGRect(x: 40, y: 272, width: 200, height: 28)],
                                   tap: [CGRect(x: 100, y: 276, width: 60, height: 20)])
check("on a grab area and off every control, it drags", inStrip(60, 286, markers: markers))
check("on a control it never does, even over a grab area", !inStrip(130, 286, markers: markers))
check("one pixel left of the control edge, it does", inStrip(99.999, 286, markers: markers))
check("on the control's right edge it is already the grab area again", inStrip(160, 286, markers: markers))
check("outside every grab area it does not", !inStrip(300, 286, markers: markers))
check("a header with no markers laid out yet grabs nothing",
      !inStrip(60, 286, markers: TitleBarDrag.Markers(grab: [], tap: [])))

// 4. The 3pt threshold, radial, every direction.
func start() -> TitleBarDragSession {
    TitleBarDragSession(startMouse: CGPoint(x: 500, y: 500), startOrigin: CGPoint(x: 100, y: 100))
}
func begins(_ dx: CGFloat, _ dy: CGFloat) -> Bool {
    var s = start()
    return s.move(to: CGPoint(x: 500 + dx, y: 500 + dy)) != nil
}
check("2.99pt right is still a click", !begins(2.99, 0))
check("exactly 3pt right is still a click", !begins(3, 0))
check("3.01pt right starts the move", begins(3.01, 0))
check("3.01pt left", begins(-3.01, 0))
check("2.99pt up and 3pt down are clicks", !begins(0, 2.99) && !begins(0, -3))
check("3.01pt up and down", begins(0, 3.01) && begins(0, -3.01))
check("a 2.1 x 2.1 diagonal (2.97pt) is a click, 2.2 x 2.2 (3.11pt) moves", !begins(2.1, 2.1) && begins(2.2, 2.2))
check("a 3-4-5 diagonal (5pt) moves", begins(3, 4))
do {
    var s = start()
    check("a click that never travels writes nothing",
          s.move(to: CGPoint(x: 501, y: 500)) == nil && s.move(to: CGPoint(x: 500, y: 502.5)) == nil
              && s.steps == 0 && !s.active)
}

// 5. The grab point: origin = press origin + pointer travel, and nothing else.
do {
    var s = start()
    let o = s.move(to: CGPoint(x: 510, y: 480))
    check("horizontal and vertical travel add straight on", o == CGPoint(x: 110, y: 80))
}
do {
    // The pointer leaves the main display to the left (negative global x), as on a left-hand screen.
    var s = TitleBarDragSession(startMouse: CGPoint(x: 100, y: 300), startOrigin: CGPoint(x: 50, y: 200))
    check("negative coordinates", s.move(to: CGPoint(x: -1500, y: 300)) == CGPoint(x: -1550, y: 200))
}
do {
    // Across to a display stacked above (y beyond the first display's height) and straight back.
    var s = TitleBarDragSession(startMouse: CGPoint(x: 1000, y: 1000), startOrigin: CGPoint(x: 900, y: 800))
    check("vertical crossing to a display above", s.move(to: CGPoint(x: 1000, y: 1500)) == CGPoint(x: 900, y: 1300))
}
do {
    // Back and forth over a display boundary at x = 1920: the origin never re-bases.
    var s = TitleBarDragSession(startMouse: CGPoint(x: 1700, y: 400), startOrigin: CGPoint(x: 1500, y: 350))
    var writes = 0
    var last = CGPoint.zero
    for x in [1750.0, 1900, 1925, 2400, 1919, 1500, 2500, 1700] as [CGFloat] {
        if let o = s.move(to: CGPoint(x: x, y: 400)) { writes += 1; last = o }
    }
    check("every valid move writes once (8 moves, 8 writes)", writes == 8 && s.steps == 8)
    check("back at the press point, the window is back at its press origin", last == CGPoint(x: 1500, y: 350))
    check("and the pointer sits exactly where it was in the window (0, 0)",
          s.deviation(frameOrigin: last) == CGSize(width: 0, height: 0))
}
do {
    var s = start()
    _ = s.move(to: CGPoint(x: 520, y: 520))
    check("once started, a return inside the threshold still carries the window",
          s.move(to: CGPoint(x: 501, y: 500)) == CGPoint(x: 101, y: 100))
    check("a window sitting 3pt right and 4pt low of the grab point reports (3, 4)",
          s.deviation(frameOrigin: CGPoint(x: 104, y: 96)) == CGSize(width: 3, height: 4))
}
check("the next press is a fresh session that starts below the threshold", { var s = start(); return !s.active && s.move(to: CGPoint(x: 501, y: 500)) == nil }())

// 5b. The frame accepted while carrying: the strip (28pt) only has to stay on SOME display, so a
//     display stacked above or beside is reachable (AppKit's own clamp stopped at the edge of one).
let mainScreen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
let above = CGRect(x: 0, y: 1080, width: 1920, height: 1055)
let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
let rightScreen = CGRect(x: 1920, y: 0, width: 1920, height: 1055)
func constrain(_ x: CGFloat, _ y: CGFloat, _ screens: [CGRect]) -> CGRect {
    TitleBarDrag.constrained(CGRect(x: x, y: y, width: 480, height: 300), stripHeight: 28, screens: screens)
}
func rect(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: 480, height: 300) }
let all = [mainScreen, above, leftScreen, rightScreen]
check("a window on the display above is left alone", constrain(500, 1500, all) == rect(500, 1500))
check("…and so is one whose strip still touches the display below it (1042...1070 over 1055)",
      constrain(500, 770, all) == rect(500, 770))
check("a window on the display to the left or right is left alone",
      constrain(-1500, 400, all) == rect(-1500, 400) && constrain(2500, 400, all) == rect(2500, 400))
check("pushed beyond the only display, up and right: the strip comes back with 80pt inside",
      constrain(3000, 2000, [mainScreen]) == rect(1840, 755))
check("…beyond its left edge", constrain(-1000, 400, [mainScreen]) == rect(-400, 400))
check("…below its bottom edge", constrain(500, -500, [mainScreen]) == rect(500, -272))
check("with several displays it goes to the nearest one",
      constrain(5000, 400, [mainScreen, rightScreen]) == rect(3760, 400))
check("with no display to measure against it changes nothing", constrain(5000, 5000, []) == rect(5000, 5000))

// 6. The wiring, read as CODE (comments stripped, so a doc comment cannot satisfy a check).
func code(of path: String) -> String {
    let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        var quotes = 0
        for index in line.indices {
            if line[index] == "\"" { quotes += 1 }
            if quotes % 2 == 0, line[index] == "/", line.index(after: index) < line.endIndex,
               line[line.index(after: index)] == "/" { return line[..<index] }
        }
        return line
    }.joined(separator: "\n")
}
func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

let win = code(of: "Tally/MenuBar/TitleBarDragWindow.swift")
check("the shared window turns the native move off", win.contains("isMovable = false"))
check("…tracks the press itself, one frame write per event, no performDrag",
      win.contains("override func sendEvent") && count("setFrameOrigin(origin)", in: win) == 1
          && !win.contains("performDrag"))
check("the position is saved at exactly one place, which is the end of a drag",
      count("saveFrame(usingName:", in: win) == 1 && win.contains("endDrag(save: true)"))
check("a drag also ends on losing key, closing and a display change",
      win.contains("override func resignKey() {\n        endDrag(")
          && win.contains("override func close() {\n        endDrag(")
          && win.contains("didChangeScreenParametersNotification"))
check("a press only starts a drag on a single left click, never control-click",
      win.contains("event.clickCount == 1") && win.contains("!event.modifierFlags.contains(.control)"))

check("while it carries, the frame is held to 'some display', not the one it is on; otherwise AppKit's rule",
      win.contains("guard session?.active == true else { return super.constrainFrameRect(")
          && win.contains("TitleBarDrag.constrained(frameRect,"))
check("a display change ends the carry before it puts the window back on a screen",
      { guard let a = win.range(of: "self.endDrag(save: false)"), let b = win.range(of: "clampOnScreen()")
        else { return false }
        return a.lowerBound < b.lowerBound }())

for (name, path) in [("settings", "Tally/MenuBar/SettingsWindowController.swift"),
                     ("tally command", "Tally/MenuBar/TallyCommandWindowController.swift"),
                     ("welcome", "Tally/MenuBar/WelcomeWindowController.swift"),
                     ("dashboard", "Tally/MenuBar/MainWindowController.swift")] {
    let source = code(of: path)
    check("the \(name) window is the shared class, built nowhere else",
          source.contains("TitleBarDragWindow(") && !source.contains(" NSWindow(")
              && !source.contains("=NSWindow(") && !source.contains("isMovableByWindowBackground")
              && !source.contains("setFrameAutosaveName"))
}
for (name, path) in [("settings", "Tally/MenuBar/SettingsWindowController.swift"),
                     ("tally command", "Tally/MenuBar/TallyCommandWindowController.swift"),
                     ("welcome", "Tally/MenuBar/WelcomeWindowController.swift")] {
    check("the \(name) window's Debug capture window keeps the shared class",
          code(of: path).contains("Window: TitleBarDragWindow {") || code(of: path).contains("CaptureKeyWindow: TitleBarDragWindow {"))
}
let settings = code(of: "Tally/MenuBar/SettingsWindowController.swift")
check("the settings window keeps its saved-position key, restored through the shared class",
      settings.contains("window.restoreFrame(named: \"TallySettingsWindow.v6\")"))
let sizer = code(of: "Tally/MenuBar/SurfaceSizer.swift")
check("the dashboard's saved position is restored through it too (its key stays v3)",
      sizer.contains("draggable.restoreFrame(named: autosaveName)")
          && code(of: "Tally/MenuBar/MainWindowController.swift").contains("autosaveName: \"TallyMainWindow.v3\""))
let main = code(of: "Tally/MenuBar/MainWindowController.swift")
check("the dashboard grabs only its marked header areas, and pauses its height cap through the drag",
      main.contains("window.grabsOnlyMarkedAreas = true") && !main.contains("willMoveNotification")
          && win.contains("PanelDrag.begin()"))

if failures > 0 { print("\(failures) FAILED"); exit(1) }
print("OK")
