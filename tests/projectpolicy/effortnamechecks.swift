import Foundation

// A claude effort that is not a name (`hig`, B-5936) neither gets stored by `project set` nor reaches
// a launch from a profile that already holds one.

func runEffortNameChecks(setSource: String) {
    check("set refuses a claude effort that is not a name, before it reads the file",
          setSource.contains("providerID == \"claude\", let effort, !isClaudeEffortName(effort) {")
              && setSource.range(of: "isClaudeEffortName")!.lowerBound
                  < setSource.range(of: "readProjectPoliciesForWrite")!.lowerBound)

    var heard: [String] = []
    warnTee = { heard.append($0) }
    defer { warnTee = nil }

    // The sample from the field: a profile that already holds the typo.
    let stored = ProjectPolicy(model: "opus", effort: "hig")
    let launchable = launchableProfile(stored, providerID: "claude")
    check("a stored non-name effort is dropped from the launch profile", launchable.effort == nil)
    check("…and the model next to it is kept", launchable.model == "opus")
    check("…with one line saying which value was ignored",
          heard.count == 1 && heard[0].contains("ignored effort \"hig\""))
    let args = applyLaunchDefaults([], policy: effectivePolicy(LaunchPolicy(), project: launchable),
                                   providerID: "claude")
    check("…so the child's arguments carry no --effort at all", !args.contains("--effort") && !args.contains("hig"))

    // The app's own default is the next layer down and still applies.
    var app = LaunchPolicy()
    app.effort = "high"
    let fellBack = applyLaunchDefaults([], policy: effectivePolicy(app, project: launchable), providerID: "claude")
    check("…and the app default takes over, next to the profile's model",
          fellBack == ["--model", "opus", "--effort", "high"])

    heard = []
    let good = launchableProfile(ProjectPolicy(effort: "xhigh"), providerID: "claude")
    check("a real name goes through untouched, silently", good.effort == "xhigh" && heard.isEmpty)
    check("so does the undocumented alias", launchableProfile(ProjectPolicy(effort: "ultracode"),
                                                              providerID: "claude").effort == "ultracode")
    check("codex effort names are not this check's to judge",
          launchableProfile(ProjectPolicy(effort: "hig"), providerID: "codex").effort == "hig" && heard.isEmpty)
}
