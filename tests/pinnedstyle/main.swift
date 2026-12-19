import Foundation

// PinnedStyle.resolve: the stored pin choice, current keys first, the single legacy key only when
// the new form key is absent. Compiled with Tally/Stores/DisplaySettings.swift only.
var fails = 0

func check(_ name: String, form: String?, axis: String?, legacy: String?, launched: Bool = true, _ style: PinnedStyle, _ direction: PinnedAxis) {
    let got = PinnedStyle.resolve(form: form, axis: axis, legacy: legacy, hasLaunchedBefore: launched)
    if got.0 == style && got.1 == direction {
        print("PASS: \(name)")
    } else {
        print("FAIL: \(name): got (\(got.0), \(got.1)), want (\(style), \(direction))")
        fails += 1
    }
}

check("nothing stored", form: nil, axis: nil, legacy: nil, .full, .vertical)
check("legacy full", form: nil, axis: nil, legacy: "full", .full, .vertical)
check("legacy row becomes labeled horizontal", form: nil, axis: nil, legacy: "row", .labeled, .horizontal)
check("legacy column becomes labeled vertical", form: nil, axis: nil, legacy: "column", .labeled, .vertical)
check("legacy garbage", form: nil, axis: nil, legacy: "garbage", .full, .vertical)
check("new keys win over the legacy key", form: "rings", axis: "horizontal", legacy: "column", .rings, .horizontal)
check("form without axis defaults vertical", form: "labeled", axis: nil, legacy: nil, .labeled, .vertical)
check("unknown form and axis", form: "bogus", axis: "bogus", legacy: nil, .full, .vertical)
check("axis key alone keeps the legacy style", form: nil, axis: "horizontal", legacy: "full", .full, .horizontal)
check("form present ignores a legacy row for direction", form: "rings", axis: nil, legacy: "row", .rings, .vertical)

// A Mac that has never run Tally and holds no pin choice starts on the edge strip, pinned. Everyone
// else is untouched: any stored key, or a launch record, keeps today's values.
check("fresh install starts on edge", form: nil, axis: nil, legacy: nil, launched: false, .edge, .vertical)
check("launched before with nothing stored keeps full", form: nil, axis: nil, legacy: nil, launched: true, .full, .vertical)
check("0.85.151 user with stored full keeps full", form: "full", axis: "vertical", legacy: nil, launched: true, .full, .vertical)
check("stored full keeps full even if the launch record is missing", form: "full", axis: nil, legacy: nil, launched: false, .full, .vertical)
check("legacy key alone blocks the fresh default", form: nil, axis: nil, legacy: "full", launched: false, .full, .vertical)
check("garbage form is not a fresh install", form: "bogus", axis: nil, legacy: nil, launched: false, .full, .vertical)
check("fresh install keeps a stored axis", form: nil, axis: "horizontal", legacy: nil, launched: false, .edge, .horizontal)

func checkBool(_ name: String, _ got: Bool, _ want: Bool) {
    if got == want { print("PASS: \(name)") } else { print("FAIL: \(name): got \(got), want \(want)"); fails += 1 }
}
checkBool("fresh install: nothing stored", PinnedStyle.isFreshInstall(form: nil, legacy: nil, hasLaunchedBefore: false), true)
checkBool("fresh install: form stored", PinnedStyle.isFreshInstall(form: "full", legacy: nil, hasLaunchedBefore: false), false)
checkBool("fresh install: legacy stored", PinnedStyle.isFreshInstall(form: nil, legacy: "row", hasLaunchedBefore: false), false)
checkBool("fresh install: launched before", PinnedStyle.isFreshInstall(form: nil, legacy: nil, hasLaunchedBefore: true), false)
checkBool("fresh install starts pinned", PinnedStyle.initialPin(stored: nil, freshInstall: true), true)
checkBool("existing user who never pinned stays unpinned", PinnedStyle.initialPin(stored: nil, freshInstall: false), false)
checkBool("existing user who pinned stays pinned", PinnedStyle.initialPin(stored: true, freshInstall: false), true)
checkBool("stored unpin wins even on a fresh-looking machine", PinnedStyle.initialPin(stored: false, freshInstall: true), false)

if PinnedStyle.allCases == [.rings, .labeled, .full, .edge] && PinnedAxis.allCases == [.vertical, .horizontal] {
    print("PASS: case order")
} else {
    print("FAIL: case order")
    fails += 1
}

fails += geometryChecks()

if fails > 0 { print("\(fails) failed"); exit(1) }
print("ALL PASS")
