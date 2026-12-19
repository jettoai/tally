import Foundation

// The pin a launch can carry in, how its flags are read off and put back on a command line, and
// what counts as a model or effort value. Split out of LaunchDecision.swift for file size.

/// The pair a session is pinned to, or the empty pin that means it follows the layers below it.
///
/// A value type because the two axes travel together everywhere: into the request
/// (ModelRequest.swift), into the relaunch plan (RelaunchPlan.swift), across the self-update exec
/// (ResuperviseContract.swift), and out again. A launch can carry one in as well
/// (`--pin-model`).
struct SessionModelPin: Codable, Equatable {
    var model: String?
    var effort: String?
    /// Where each axis came from (B-6067). nil means unknown and is read as `explicit`, so a pin
    /// from a build that predates the field (an old `.launch`, an old `--session-model`) is kept.
    var modelSource: PinSource? = nil
    var effortSource: PinSource? = nil
    /// When each axis was chosen, epoch seconds; nil is unknown and keeps the pin. A project
    /// setting written LATER than this wins on resume (`releasingSystemPins`). Not part of `==`:
    /// a time says when, not what, so the same pair chosen again is still the same pair.
    var modelSetAt: Double? = nil
    var effortSetAt: Double? = nil

    var isEmpty: Bool { model == nil && effort == nil }

    /// An unknown source IS an explicit one, so the two compare equal: only a pin the system put
    /// there (`adopted`, `inherited`) differs from the same value chosen by a person.
    static func == (lhs: SessionModelPin, rhs: SessionModelPin) -> Bool {
        lhs.model == rhs.model && lhs.effort == rhs.effort
            && (lhs.modelSource ?? .explicit) == (rhs.modelSource ?? .explicit)
            && (lhs.effortSource ?? .explicit) == (rhs.effortSource ?? .explicit)
    }
}

extension SessionModelPin {
    enum Axis { case model, effort }

    /// Whether a person's instruction given at `at` is the newest this axis has heard. An empty axis,
    /// an axis the system put there and an axis of unknown age all yield; a person's axis yields only
    /// to an instruction that is not older than it (at equal times the one that arrives later wins).
    func yields(_ axis: Axis, to at: Double) -> Bool {
        let (value, source, setAt) = axis == .model ? (model, modelSource, modelSetAt)
                                                    : (effort, effortSource, effortSetAt)
        guard value != nil, (source ?? .explicit) == .explicit, let setAt else { return true }
        return at >= setAt
    }

    /// THE ONLY WRITER of a pinned axis while a session runs (B-6067): value, source and time move
    /// together or not at all, so no axis ever holds a value paired with a time that was not its own.
    /// Returns whether the instruction was taken.
    @discardableResult
    mutating func take(_ axis: Axis, _ value: String, at: Double) -> Bool {
        guard yields(axis, to: at) else { return false }
        switch axis {
        case .model: (model, modelSource, modelSetAt) = (value, .explicit, at)
        case .effort: (effort, effortSource, effortSetAt) = (value, .explicit, at)
        }
        return true
    }
}

/// Who chose a pinned axis. `explicit` is a person's instruction (`tally model`, a `/model` they
/// picked) and outlives every restart; `adopted` and `inherited` are values the system carried in
/// (an observed model, a launch default), which a resumed supervisor lets go of so the project's
/// current setting applies (`releasingSystemPins`, FollowAdoption.swift).
enum PinSource: String, Codable {
    case explicit, adopted, inherited
}

/// Whether the options carry `flag`, in either spelling (`--model x`, `--model=x`).
func carriesFlag(_ args: [String], _ flag: String) -> Bool {
    optionsOnly(args).contains { $0 == flag || $0.hasPrefix(flag + "=") }
}

/// Tally's own flags that hand a reopened session the pin it had (the restore passes them).
private let pinAxisFlags = [(pin: "--pin-model", claude: "--model"), (pin: "--pin-effort", claude: "--effort")]

/// `--pin-model <m>` / `--pin-effort <e>` taken out of the options. A flag with no usable value is
/// dropped as well and named in `rejected`, so neither ever reaches the CLI.
func takingPinFlags(_ args: [String]) -> (rest: [String], pin: SessionModelPin?, rejected: [String]) {
    var rest = args
    var values: [String?] = []
    var rejected: [String] = []
    for flag in pinAxisFlags.map(\.pin) {
        var value: String?
        while let index = optionsOnly(rest).firstIndex(of: flag) {
            rest.remove(at: index)
            if index < optionsOnly(rest).count, !rest[index].hasPrefix("-") {
                let next = rest.remove(at: index)
                if isLaunchAxisValue(next) { value = next; continue }
            }
            rejected.append(flag)
        }
        values.append(value)
    }
    let pin = SessionModelPin(model: values[0], effort: values[1])
    return (rest, pin.isEmpty ? nil : pin, rejected)
}

/// A restored pin's pair put on the args ahead of the launch defaults, so no default overrides it
/// and the accounts are scored for it. Added after `launchIntent` read what was typed, so neither
/// flag counts as typed: both axes follow, the pin stands the follow down, and releasing it follows
/// the defaults again.
func injectingRestoredPin(_ args: [String], _ pin: SessionModelPin?) -> [String] {
    let values = [pin?.model, pin?.effort]
    return injectingOptions(args, zip(pinAxisFlags, values).flatMap { flag, value in
        value.map { [flag.claude, $0] } ?? []
    })
}

// MARK: - Launch axis values

/// Whether a value is usable as a launch axis: a model or an effort name, and nothing else.
///
/// Letters, digits, dot, underscore, colon and dash, ASCII only - every model and effort name any
/// provider here has ever used (`opus`, `gpt-5.6-sol`, `us.anthropic.claude-opus-4:1`, `xhigh`) fits
/// inside that, and nothing a shell reacts to does.
///
/// A FULL BEDROCK ARN DOES NOT FIT, and that is a decision rather than an oversight (raised in
/// review, 2026-08-07, deferred deliberately). Those carry `/`, which this refuses. Widening it for
/// the model axis alone would put the two entrances that share this rule - `tally project set
/// --model` and `tally model` - in disagreement about what may be stored; and this is one half of
/// the shell-injection fix below, so loosening one lock for a case nobody has hit is a bad trade.
/// Supporting such an id means widening BOTH entrances and adding the quoting tests that go with it,
/// which is its own change.
///
/// The entrance half of the shell-injection fix whose other half is `shellSingleQuoted`
/// (LaunchDir.swift, where the mechanism is written down). Quoting alone would leave the profile
/// itself holding a payload for whichever reader is written next; refusing it here alone would
/// leave every profile an older build already wrote unquoted. Neither lock covers the other.
///
/// A value that is itself a flag is not a model, the same rule `launchPrimaryModel` states for the
/// same reason (Snapshot.swift): `optionValue` hands back whatever token follows the flag, so
/// `tally project set --model --account "Claude 4"` read `--account` as the model - and the dash is
/// a legal character, so everything above waved it through. What got stored was then injected back
/// as `--model --account`, breaking the launch it was meant to steer. The dash is legal INSIDE a
/// name (`gpt-5.6-sol`) and never at the front of one.
func isLaunchAxisValue(_ value: String) -> Bool {
    !value.isEmpty && !value.hasPrefix("-") && value.allSatisfy {
        $0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0))
    }
}

/// The row a launch takes because this project prefers the account set for Claude in Chrome, or
/// nil to keep the headroom pick. Every gate the automatic pick applies still holds: the account has
/// to be in the pick's field (eligible for the model, not quarantined), above its owner's reserve
/// whatever `--spend-reserve` says (that flag is about running out of room, not about naming this
/// account), and comfortable, because the idle rebalance moves a session off an account that is not
/// (Rebalance.swift) and would undo this choice on the first quiet tick.
/// (Comfortable already implies above the reserve, AccountBinding.swift; both guards stay so the
/// reserve rule is readable here.)
func chromeLaunchRow(_ id: String?, providerID: String, in snapshot: Snapshot,
                     primaryModel: String?, quarantined: Set<String>,
                     reserves: AccountReserves, now: Date) -> Snapshot.Account? {
    guard let id,
          let row = pickField(providerID: providerID, in: snapshot, primaryModel: primaryModel,
                              excluding: quarantined).first(where: { $0.id == id }),
          aboveReserve(row, primaryModel: primaryModel, reserves: reserves, now: now),
          accountIsComfortable(row, primaryModel: primaryModel, reserves: reserves, now: now)
    else { return nil }
    return row
}

func chromeLaunchNotice(_ row: Snapshot.Account) -> String {
    "Claude in Chrome is on for this project: launching on \(row.label), the account set for Chrome"
}
