import AppKit
import Darwin
import os

/// Resolve the host of the clicked session before asking any app to come forward.
/// A detached multiplexer has no UI ancestor. Its binding is stronger evidence than
/// a matching checkout in an unrelated terminal.
enum TerminalJump {
    /// Ghostty's bundle id, which is also how "is it even running" is asked before an Apple event
    /// is sent: sending one to an app that is not running LAUNCHES it, and a status board must
    /// never open a terminal nobody asked for.
    nonisolated private static let ghosttyBundleID = "com.mitchellh.ghostty"

    /// How long an activation is given to settle before it is judged, and asked again another way.
    /// The same span the pick panel gives its own foreground ask (`pickPanelActivationGrace`) and
    /// for the same reason: the request does not complete on the turn it is made, so a reading
    /// taken straight afterwards is a reading of nothing.
    private static let activationGrace: Duration = .milliseconds(600)

    /// WHERE A JUMP THAT DID NOT LAND CAN BE READ AFTERWARDS, which is the only way this rides on a
    /// desktop nobody may synthesize clicks on:
    ///
    ///     log show --last 10m --predicate 'subsystem == "ai.jetto.tally"'
    ///
    /// One line per click, carrying the values that separate the ways this can go wrong from each
    /// other (`report`). At notice rather than info or debug, because those two live only in a
    /// memory buffer a stream can watch and `log show` cannot find afterwards, which is the wrong
    /// way round for a line read AFTER somebody says the keyboard did not follow. The
    /// subsystem is a literal rather than the bundle id, so a dev build and the installed one
    /// answer one predicate.
    private static let log = Logger(subsystem: "ai.jetto.tally", category: "jump")

    /// WHAT A CLICK HAS TO TAKE IN ITS OWN TURN, because none of it can be taken afterwards: an app
    /// may activate itself while it is handling a user event, and the `Task` that runs the jump is
    /// scheduled after that event has been answered.
    struct Handover: Sendable {
        /// Whatever was in front when the card was clicked, so a click that reaches no terminal can
        /// put it back rather than leaving somebody in a status board they only clicked a row in
        /// (the same hand-back the pick panel does with its own `previousApp`). Nil when this app
        /// was already the one in front, which is nothing borrowed and so nothing to return.
        let previousApp: NSRunningApplication?
        /// Ghostty, or nil when it is not running - which is also the standing refusal to launch a
        /// terminal nobody asked for (see `ghosttyBundleID`).
        let terminal: NSRunningApplication?
        /// The window the click landed in, for the log line and nothing else. READ RATHER THAN
        /// DECLARED: the key window at the moment of the press IS the clicked surface (a
        /// non-activating panel makes itself key as the press lands - `MeasuredHostingView`), so a
        /// host passed down from the view would be a second statement of the same fact, able to
        /// disagree with it.
        let surface: String
        let click: NSPoint

        /// Put the foreground back where the click found it, for a trip that did not happen. ONE
        /// STATEMENT OF IT, because both exits that can fail want it and a second copy is the one
        /// that forgets the guard: an app that no longer holds the foreground has nothing to hand
        /// over, and handing one anyway would take the screen from whatever the person moved on to
        /// (the pick panel's deadline refuses for the same reason).
        @MainActor
        func giveBack() { if NSApp.isActive { previousApp?.activate() } }
    }

    /// Take the foreground during the synchronous click. Only yield it after identifying the owner.
    @MainActor
    static func prepare() -> Handover {
        TerminalJumpNotice.shared.clear()
        let surface = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
        let front = NSWorkspace.shared.frontmostApplication
        let ours = front?.processIdentifier == NSRunningApplication.current.processIdentifier
        let terminal = runningApplication(ghosttyBundleID)
        NSApp.activate()
        return Handover(previousApp: ours ? nil : front, terminal: terminal, surface: surface, click: NSEvent.mouseLocation)
    }

    /// Shared by session cards, login alerts and notifications.
    @MainActor
    @discardableResult
    static func jump(directory: String?, childPid: Int?, from handover: Handover) async -> Bool {
        await jumpOutcome(directory: directory, childPid: childPid, from: handover, allowMark: true) != .failed
    }

    /// How far a jump got, which a Bool cannot say: `true` also meant "brought a terminal forward".
    enum Outcome: Equatable, Sendable {
        /// The surface this very session runs in was found and focused (`tty`, or the mark it answered).
        case focused
        /// Somewhere near it: the first surface standing in the checkout, or only the terminal app.
        /// A person who lands here has not been shown this session, so nothing is marked looked-at.
        case fallback
        case failed
    }

    /// The device and the session's own mark name exactly one surface; the checkout names a repository.
    static func outcome(of match: SurfaceMatch) -> Outcome { match == .directory ? .fallback : .focused }

    /// `jump`, with the three ends told apart. `allowMark` is the marked pass that writes a title to
    /// the session's terminal: on for the cards that always had it, off for the merged page.
    @MainActor
    static func jumpOutcome(directory: String?, childPid: Int?, from handover: Handover,
                            allowMark: Bool = false) async -> Outcome {
        let directory = directory ?? ""
        let folder = (directory as NSString).lastPathComponent
        if let child = childPid.flatMap({ pid_t(exactly: $0) }), child > 1 {
            let desktop = DesktopJump(child: child, supervisor: parentProcess(child))
            let herdr = runningApplication("dev.herdr.app")
            let result = await desktop.resolve(.focus, app: herdr)
            switch result {
            case .pane(let id):
                guard let herdr, !herdr.isTerminated, retryMayTakeForeground(
                    front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    handover: handover, target: herdr) else { break }
                bringForward(herdr)
                let landed = await land(on: herdr, matched: .herdr, surface: id, from: handover, directory: folder)
                guard landed, await desktop.resolve(.confirm, app: herdr) == .pane(id: id),
                      frontmost(is: herdr).landed else { return .fallback }
                return .focused
            case .reconnect(let address, let spaces):
                await desktop.offer(address: address, spaces: spaces, folder: folder, app: herdr, from: handover)
                return .fallback
            case .unavailable, .requested, .document:
                break
            case .direct:
                let terminalPID = terminalOwnerPID(for: child)
                guard let owner = owningApplication(of: terminalPID) else { break }
                if let ghostty = handover.terminal, owner.processIdentifier == ghostty.processIdentifier {
                    NSApp.yieldActivation(to: ghostty)
                    let device = controllingTTY(of: terminalPID)
                    let tty = readsSurfaceTTY(ghostty) ? device : nil
                    if device != nil || !directory.isEmpty,
                       let answer = await focusGhostty(directory: directory, tty: tty, device: device, allowMark: allowMark) {
                        let landed = await land(on: ghostty, matched: answer.match, surface: answer.surface,
                                                from: handover, directory: folder)
                        return landed ? outcome(of: answer.match) : .fallback
                    }
                }
                await land(on: owner, matched: nil, surface: nil, from: handover, directory: folder)
                return .fallback
            }
        }
        // No verified host. A running Ghostty alone says nothing about ownership.
        NSSound.beep()
        handover.giveBack()
        report(handover: handover, matched: nil, surface: nil, target: nil,
               front: NSWorkspace.shared.frontmostApplication, key: NSApp.keyWindow,
               directory: folder)
        return .failed
    }

    /// Bring an app forward AND THEN LOOK, once, a grace later - which is the difference between a
    /// request and an outcome. `NSRunningApplication.activate(from:options:)` returns whether the
    /// system ALLOWED the ask, and its own header adds that the app may not be activated at all; the
    /// pinned panel's own foreground ask is judged after exactly this kind of pause, for exactly
    /// this reason (`PickPanelController.judgeGrace`).
    ///
    /// A JUMP THAT FOUND ITS SURFACE ASKS FOR NOTHING HERE, which is the difference between landing
    /// on a tab and landing on a terminal: the script has already brought the app forward and
    /// focused the one surface, and an activation made from this side afterwards puts the window
    /// GHOSTTY calls frontmost back on top of it (`bringForward`). So the ask is made only where no
    /// surface was found and "the right app" is the whole of what was aimed at. THE LOOKING BELOW
    /// STILL HAPPENS ON EVERY EXIT: the script's `activate` is as declinable as this one, and an
    /// outcome nobody read is the defect this grace exists for.
    ///
    /// TWO THINGS CAN STILL BE WRONG AT THAT POINT, and they are not the same thing:
    ///
    ///   - THE TERMINAL IS NOT IN FRONT: the ask went nowhere. It is then made along the other
    ///     road, LaunchServices - the one `open -a` uses - which reaches activation by a different
    ///     authorisation than an app-to-app transfer does. Never for an app that has since exited,
    ///     because that call would LAUNCH it, and never over somebody who has moved on
    ///     (`retryMayTakeForeground`).
    ///   - THE TERMINAL IS IN FRONT AND THE KEYBOARD IS STILL HERE: a non-activating panel can hold
    ///     the key window while another app is active, which puts the window up and leaves the
    ///     typing behind - the same symptom as the first case and a different cause. Giving up the
    ///     activation this click took is the only lever AppKit sanctions here: `NSWindow.resignKey`
    ///     is documented as never to be called directly, and ordering the panel out would take away
    ///     the surface the person pinned. Whether that is enough is what `key=` in the log line
    ///     says, and it is the one question the source cannot answer on its own.
    @discardableResult @MainActor
    private static func land(on target: NSRunningApplication, matched: SurfaceMatch?,
                             surface: String?, from handover: Handover, directory: String) async -> Bool {
        if matched == nil { bringForward(target) }
        try? await Task.sleep(for: activationGrace)
        let settled = frontmost(is: target)
        if !settled.landed,
           retryMayTakeForeground(front: settled.app?.processIdentifier, handover: handover,
                                  target: target),
           !target.isTerminated, let bundle = target.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: bundle,
                                                             configuration: configuration)
            try? await Task.sleep(for: activationGrace)
        }
        let key = NSApp.keyWindow
        let (front, landed) = frontmost(is: target)
        if landed, key != nil { NSApp.deactivate() }
        // The foreground was borrowed for a trip that did not happen, so it goes back to whoever
        // had it rather than being left with a status board (`Handover.giveBack`).
        if !landed { handover.giveBack() }
        report(handover: handover, matched: matched, surface: surface, target: target, front: front,
               key: key, directory: directory)
        return landed
    }

    /// Who is in front, and whether that is the app that was asked for - BOTH OUT OF ONE READ. Two
    /// looks a line apart can disagree, and then the decision below and the line that reports it
    /// would be describing different moments.
    private static func frontmost(is app: NSRunningApplication)
        -> (app: NSRunningApplication?, landed: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        return (front, front?.processIdentifier == app.processIdentifier)
    }

    /// Whether the second road is still ours to take, asked of who is in front a grace after the
    /// first ask.
    ///
    /// A CLICK IS NOT A STANDING CLAIM ON THE SCREEN. The retry runs 600ms after the press, and in
    /// that window the person may have gone somewhere else entirely - a browser, their editor. The
    /// LaunchServices road then does exactly what it is for and takes the foreground away from
    /// whatever they moved to, for a trip they have already abandoned. The first ask cannot do
    /// this (an app-to-app transfer needs the holder to yield, and a third party has not), which is
    /// why the guard belongs on the retry alone.
    ///
    /// THE CHAIN THE CLICK ITSELF INVOLVED IS WHAT MAY BE TAKEN FROM: this app, whatever it
    /// borrowed the foreground from, and the terminal being aimed at. Anything else in front means
    /// somebody chose it. The same shape as `Handover.giveBack`, which refuses to hand a foreground
    /// back once this app has stopped holding one.
    ///
    /// FRONT UNREADABLE FAILS OPEN, deliberately: no third party can be named, so there is nobody
    /// to interrupt, and this is the reading that keeps the behaviour that stood before the guard.
    private static func retryMayTakeForeground(front: pid_t?, handover: Handover,
                                               target: NSRunningApplication) -> Bool {
        retryMayTakeForeground(front: front, ours: NSRunningApplication.current.processIdentifier,
                               previous: handover.previousApp?.processIdentifier,
                               target: target.processIdentifier)
    }

    /// The rule itself, over pids, so it can be asserted without a desktop to arrange.
    static func retryMayTakeForeground(front: pid_t?, ours: pid_t, previous: pid_t?,
                                       target: pid_t) -> Bool {
        guard let front else { return true }
        return front == ours || front == previous || front == target
    }

    /// One line per click, in the terms that tell the failures apart: which surface it came from,
    /// which pass answered, WHICH SURFACE THAT PASS LANDED ON, which checkout was being aimed at,
    /// where the foreground was before and after, and whether a window here is still holding the
    /// keyboard. Every value is public because none of them is more than a bundle id, a window
    /// class, a pass name, a surface's own identity or the LAST COMPONENT of the checkout - the
    /// path itself is deliberately still not among them, and the folder is here because "the wrong
    /// tab" and "the wrong repository" read identically without it.
    ///
    /// `sid=` IS WHAT MAKES TWO CLICKS COMPARABLE. A pass name says how the surface was found and
    /// nothing about which one it was, so two clicks on two different cards that both answered
    /// `dir` read identically whether they reached two tabs or the same tab twice - which is the
    /// exact complaint this line exists to settle.
    @MainActor
    private static func report(handover: Handover, matched: SurfaceMatch?, surface: String?,
                               target: NSRunningApplication?, front: NSRunningApplication?,
                               key: NSWindow?, directory: String) {
        log.notice("""
            jump surface=\(handover.surface, privacy: .public) \
            pass=\(matched?.rawValue ?? "none", privacy: .public) \
            sid=\(surface ?? "none", privacy: .public) \
            dir=\(directory.isEmpty ? "none" : directory, privacy: .public) \
            target=\(target?.bundleIdentifier ?? "none", privacy: .public) \
            was=\(handover.previousApp?.bundleIdentifier ?? "none", privacy: .public) \
            now=\(front?.bundleIdentifier ?? "none", privacy: .public) \
            key=\(key.map { String(describing: type(of: $0)) } ?? "none", privacy: .public)
            """)
    }

    /// Hand the foreground over to another application FROM THIS ONE, which since macOS 14 is what
    /// carrying the keyboard across takes.
    ///
    /// AN APP CANNOT SIMPLY TAKE THE FRONT ANY MORE. `NSApplication.activate` is documented to need
    /// whoever holds the foreground to yield first, and the script below asks Ghostty to activate
    /// ITSELF, which is precisely the request the system is free to decline. Declined, the window
    /// still comes up (ordering windows was never restricted, and `focus` raises the surface's
    /// window on its own), so the failure looks exactly like a working jump until the user types
    /// and the letters go wherever they were going before.
    ///
    /// NO WINDOW IS REORDERED BY THIS. `activateAllWindows` is documented to bring ALL of the app's
    /// windows forward, which on a terminal with several windows open is a request to put every one
    /// of them over whichever one the jump just picked out - the wrong tab arriving on top, by this
    /// app's own hand, after the right one had been focused. The default is the app coming forward
    /// with the window IT considers frontmost, which is what a person clicking a status row means,
    /// and is all this call is for now that the exits that found a surface no longer make it.
    @discardableResult
    @MainActor
    private static func bringForward(_ app: NSRunningApplication) -> Bool {
        NSApp.yieldActivation(to: app)
        return app.activate(from: .current, options: []) || app.activate(options: [])
    }

    // MARK: Ghostty

    /// The script sent to Ghostty, the version gate in front of it and the marker that comes back,
    /// all in `TerminalJumpScript.swift`: this file is the foreground and the process table, and
    /// that one is a conversation with a dictionary that is not this app's.
    private static func runningApplication(_ bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    // MARK: The process table

    /// The device a process is attached to, in the form Ghostty reports it ("/dev/ttys001").
    ///
    /// ASKED OF THE KERNEL RATHER THAN OF `ps`, because this runs on a click in the panel and a
    /// spawn is both slower and one more thing that can fail; `proc_pidinfo` is the same call the
    /// ancestor walk below already makes.
    ///
    /// nil IS AN ORDINARY ANSWER, not an error: a session whose child has exited, a child owned by
    /// another user (the kernel refuses), and a process with no controlling terminal at all (a
    /// daemon, or anything under launchd) all land here, and all of them are exactly the cases the
    /// directory pass was written for.
    static func controllingTTY(of pid: pid_t) -> String? {
        guard let info = bsdInfo(pid), info.e_tdev != UInt32.max else { return nil }
        guard let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return nil }
        let text = String(cString: name)
        // Older devname reports an unknown device as "??" rather than by returning nothing.
        guard !text.isEmpty, text != "??" else { return nil }
        return text.hasPrefix("/") ? text : "/dev/" + text
    }

    /// Codex's direct-input relay gives its child a private PTY, while the supervisor remains on
    /// the terminal surface that a card must focus. This is deliberately a one-parent substitution:
    /// a matching, live Codex monitoring record is the only proof that the parent owns this exact
    /// child. Every other provider and every incomplete or stale record retains the child's tty.
    static func terminalOwnerPID(for child: pid_t,
                                 parent: (pid_t) -> pid_t? = { TerminalJump.parentProcess($0) },
                                 monitoring: (String) -> SessionMonitoring? = {
                                     SessionMonitoring.read(pid: $0, dir: supervisorStateDir)
                                 },
                                 generation: (pid_t) -> Int64? = { SessionMonitoring.generation($0) }) -> pid_t {
        guard child > 0,
              let supervisor = parent(child), supervisor > 0,
              let identity = monitoring(String(supervisor)),
              identity.provider == "codex",
              identity.supervisorPID == supervisor,
              identity.childPID == child,
              let recordedStart = identity.childStart,
              recordedStart == generation(child) else { return child }
        return supervisor
    }

    /// A process's kernel record, or nil when the pid is gone or belongs to another user.
    private static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    // MARK: The universal fallback

    /// Walk up from the Claude Code process until an ancestor is an application, and answer with
    /// it. FOUND RATHER THAN BROUGHT FORWARD, so this exit is carried across by the same `land` the
    /// other two are: an app that is asked for and does not arrive has to be judged wherever it was
    /// asked for, and a second copy of that judgement here is a copy that drifts.
    ///
    /// A TERMINAL EMULATOR IS AN APPLICATION AND A SHELL IS NOT, which is the whole rule and the
    /// reason this needs no list of terminal names: `claude` is a child of a shell, which is a
    /// child of the emulator, and `NSRunningApplication` answers for exactly the last of those.
    /// Bounded, because a cycle in the process table (or a pid reused underneath the walk) would
    /// otherwise be an infinite loop in the app's main actor; eight is the same ceiling the CLI's
    /// own ancestor walk uses.
    @MainActor
    private static func owningApplication(of pid: pid_t) -> NSRunningApplication? {
        var current = pid
        for _ in 0 ..< 8 {
            if let app = NSRunningApplication(processIdentifier: current),
               app.activationPolicy == .regular {
                return app
            }
            guard let parent = parentProcess(current), parent > 1, parent != current else {
                return nil
            }
            current = parent
        }
        return nil
    }

    /// A process's parent, straight from the kernel. nil when the pid is gone or belongs to another
    /// user, both of which end the walk.
    private static func parentProcess(_ pid: pid_t) -> pid_t? {
        bsdInfo(pid).map { pid_t($0.pbi_ppid) }
    }
}

/// Rust checks the live binding and owns the host protocol. AppKit owns foreground and menu tracking.
private struct DesktopJump: Sendable {
    let child: pid_t
    let supervisor: pid_t?
    let start: Int64?

    init(child: pid_t, supervisor: pid_t?) {
        self.child = child
        self.supervisor = supervisor
        start = supervisor.flatMap { SessionMonitoring.generation($0) }
    }

    @MainActor func resolve(_ action: FfiDesktopAction, app: NSRunningApplication?) async -> FfiDesktopJump {
        guard let supervisor, supervisor > 1, let start else { return .unavailable }
        let pid = UInt32(clamping: app?.processIdentifier ?? 0)
        return await Task.detached(priority: .userInitiated) {
            terminalHostDesktop(stateDir: supervisorStateDir.path, home: FileManager.default.homeDirectoryForCurrentUser.path,
                                supervisor: UInt32(supervisor), start: String(start), child: UInt32(child),
                                appPid: pid, action: action)
        }.value
    }

    @MainActor final class Choice: NSObject {
        var selected: String?
        var selectedSpace: Int?
        @objc func choose(_ item: NSMenuItem) {
            selected = item.representedObject as? String
            selectedSpace = item.representedObject as? Int
        }

        func item(_ title: String, id: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            return item
        }
    }

    @MainActor func offer(address: String, spaces: [FfiHerdrSpace], folder: String, app: NSRunningApplication?,
                          from handover: TerminalJump.Handover) async {
        let bundled = Bundle.main.bundleURL.appendingPathComponent(BuildVariant.bundledCLIRelativePath).path
        let helper = BuildVariant.isDev ? "/Applications/Tally.app/Contents/Helpers/tally" : bundled
        let ready = await Task.detached(priority: .userInitiated) { FileManager.default.isExecutableFile(atPath: helper) }.value
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard NSApp.isActive || front == handover.previousApp?.processIdentifier else { return }
        let menu = NSMenu()
        let choice = Choice()
        menu.addItem(.sectionHeader(title: [folder, address].filter { !$0.isEmpty }.joined(separator: " · ")))
        let available = DesktopTerminal.allCases.filter { terminal in
            ready && (terminal == .herdr ? !spaces.isEmpty && app?.isTerminated == false : terminal.url != nil)
        }
        let preference = UserDefaults.standard.string(forKey: TerminalPreference.key) ?? "auto"
        let preferred = TerminalPreference.shared.preferred(preference, front: handover.previousApp?.bundleIdentifier,
                                                            available: available)
        func herdrItem() -> NSMenuItem {
            func target(_ space: FfiHerdrSpace, index: Int) -> NSMenuItem {
                let directory = (space.folder as NSString).abbreviatingWithTildeInPath
                let destination = spaces.count > 1
                    ? "\(space.name) · \(directory) · #\(index + 1)"
                    : space.name
                let title = String(format: L(space.id == nil ? "Create Herdr space: %@" : "New Herdr tab in %@"), destination)
                let item = choice.item(title, id: "")
                item.representedObject = index
                return item
            }
            if spaces.count == 1 { return target(spaces[0], index: 0) }
            let item = NSMenuItem(title: L("Reconnect in Herdr…"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for (index, space) in spaces.enumerated() { submenu.addItem(target(space, index: index)) }
            item.submenu = submenu
            return item
        }
        if let preferred {
            menu.addItem(preferred == .herdr ? herdrItem() : choice.item(String(format: L("Reconnect in %@"), preferred.name), id: preferred.rawValue))
        }
        let alternatives = available.filter { $0 != preferred }
        if !alternatives.isEmpty {
            let other = NSMenuItem(title: L("Reconnect with…"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for terminal in alternatives {
                submenu.addItem(terminal == .herdr ? herdrItem() : choice.item(terminal.name, id: terminal.rawValue))
            }
            other.submenu = submenu
            menu.addItem(other)
        }
        let command = "ty attach " + address
        menu.addItem(choice.item(String(format: L("Copy command: %@"), command), id: "copy"))
        menu.popUp(positioning: nil, at: handover.click, in: nil)
        if let index = choice.selectedSpace, spaces.indices.contains(index), let app, !app.isTerminated {
            // The Rust frontend mirrors a verified tmux agent to the outer Herdr terminal.
            let frontend = BuildVariant.isDev
                ? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("ty").path
                : Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ty").path
            let result = await resolve(.open(address: address, space: spaces[index], helper: frontend), app: app)
            if result == .requested {
                if NSApp.isActive {
                    NSApp.yieldActivation(to: app)
                    app.activate()
                }
                return
            }
            NSSound.beep()
        } else if let terminal = choice.selected.flatMap(DesktopTerminal.init(rawValue:)), terminal != .herdr {
            let result = await resolve(.document(address: address, helper: helper), app: app)
            if case .document(let path) = result, await TerminalPreference.open(path, with: terminal) { return }
            NSSound.beep()
        } else if choice.selected == "copy" {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
        handover.giveBack()
    }
}
