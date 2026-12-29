import AppKit
import XCTest

final class TspAgentTests: XCTestCase {
    private var events: [String] = []

    @MainActor
    private func makeView(_ ops: String, width: CGFloat = 900, height: CGFloat = 700) -> (TspSurfaceView, TspSession) {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { [weak self] data in
            self?.events.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let base = #"["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}]"#
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(base)\#(ops.isEmpty ? "" : ",")\#(ops)]}"#.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        return (view, session)
    }

    @MainActor
    private func send(_ session: TspSession, _ view: TspSurfaceView, seq: Int, _ ops: String) {
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(seq),"ops":[\#(ops)]}"#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func labels(in view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let field = view as? NSTextField { out.append(field) }
        for sub in view.subviews { out.append(contentsOf: labels(in: sub)) }
        return out
    }

    @MainActor
    private func label(_ text: String, in view: NSView) -> NSTextField? {
        labels(in: view).first { $0.stringValue.contains(text) && !$0.isHiddenOrHasHiddenAncestor }
    }

    @MainActor
    private func click(_ text: String, in view: NSView) throws {
        let field = try XCTUnwrap(label(text, in: view), "no label shows \(text)")
        var cursor: NSView? = field
        while let current = cursor {
            if let box = current as? TspInteractiveBox, let onClick = box.onClick {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                onClick(event)
                return
            }
            cursor = current.superview
        }
        XCTFail("\(text) is not clickable")
    }

    // MARK: - agent

    @MainActor
    func testAgentStatNumbersReadCompactly() {
        XCTAssertEqual(TspSurfaceView.compactCount(950), "950")
        XCTAssertEqual(TspSurfaceView.compactCount(19_400), "19K")
        XCTAssertEqual(TspSurfaceView.compactCount(1_250_000), "1.2M")
        XCTAssertEqual(TspSurfaceView.formatAgentCost(0.004), "<$0.01")
        XCTAssertEqual(TspSurfaceView.formatAgentCost(0.14), "$0.14")
        XCTAssertEqual(TspSurfaceView.shortModelName("anthropic/claude-opus-4-6"), "claude-opus-4-6")
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("agent"))
    }

    @MainActor
    func testRunningAgentRowShowsTaskStatsAndCurrentTool() throws {
        let (view, _) = makeView(#"""
        ["add","k","main",null,{"id":"k","k":"tool","p":{"name":"task","title":"Task","status":"running"},"c":[
          {"id":"k.a","k":"agent","p":{"name":"ShellAudit","agent":"task","badges":[{"text":"background"}],"task":[{"t":"Audit bash"},{"t":" · views","s":"muted"}],"status":"running","model":"anthropic/claude-sonnet-4.5","thinking":"thinkingLow","tool":{"name":"read","intent":"Reading bash renderer","age":1800},"stats":{"tools":4,"requests":3,"tokens":18400,"cost":0.04,"age":9300}}}
        ]}]
        """#)
        for text in ["ShellAudit", "task", "background", "Audit bash · views", "claude-sonnet-4.5", "3 req", "18K", "$0.04", "Reading bash renderer"] {
            XCTAssertNotNil(label(text, in: view), "agent row shows \(text)")
        }
        XCTAssertNil(label("anthropic/", in: view), "the model reads by its short name")
        XCTAssertNotNil(label("9.", in: view), "the live age counts from stats.age")
    }

    @MainActor
    func testDoneAgentFoldsItsReportAndClickSendsToggle() throws {
        let (view, _) = makeView(#"""
        ["add","k.a","main",null,{"id":"k.a","k":"agent","p":{"name":"ShellAudit","status":"done","collapsible":true,"collapsed":true,"tool":{"name":"read","intent":"stale intent"},"stats":{"took":38100}},"c":[
          {"id":"k.a.o","k":"md","p":{"text":"Report body"}}
        ]}]
        """#)
        XCTAssertNil(label("Report body", in: view), "a collapsed agent hides its report")
        XCTAssertNil(label("stale intent", in: view), "line 2 shows only while running")
        XCTAssertNotNil(label("38.1s", in: view), "a settled agent shows what it took")
        events.removeAll()
        try click("ShellAudit", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""ev":"toggle""#) && $0.contains(#""collapsed":false"#) })
        view.renderNow()
        XCTAssertNotNil(label("Report body", in: view), "opening the agent shows its report")
    }

    @MainActor
    func testRetryCountdownReplacesCurrentTool() throws {
        let (view, _) = makeView(#"""
        ["add","a","main",null,{"id":"a","k":"agent","p":{"name":"Fixer","status":"running","tool":{"name":"edit","intent":"Fixing"},"retry":{"attempt":2,"max":5,"delay":4000,"error":"overloaded"}}}]
        """#)
        XCTAssertNotNil(label("↻ retry 2/5 in", in: view))
        XCTAssertNil(label("Fixing", in: view), "the retry countdown takes line 2")
    }

    // MARK: - checklist

    @MainActor
    func testHudChecklistIsOnePillInTheActivityRowAndClickActivates() throws {
        let (view, session) = makeView(#"""
        ["add","act","dock",null,{"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
          {"id":"hud.todo","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[{"id":"p1","title":"Mail","items":[
            {"id":"1","text":"Trace the request","status":"done"},
            {"id":"2","text":"Diagnose the refusal","status":"done"},
            {"id":"3","text":"Add new-mail notifications","status":"active"},
            {"id":"4","text":"Goldens","status":"pending"}
          ]}]}}
        ]}]
        """#)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        defer {
            view.closeChecklistPopover()
            window.orderOut(nil)
        }

        XCTAssertNotNil(label("Add new-mail notifications", in: view.dockContainer))
        XCTAssertNotNil(label("2/4", in: view.dockContainer))
        XCTAssertNil(label("Goldens", in: view.dockContainer), "the HUD shows only the current item")
        XCTAssertLessThan(view.dockContainer.frame.height, 80, "the todo pill keeps the dock one line tall")
        events.removeAll()
        try click("Add new-mail notifications", in: view.dockContainer)
        XCTAssertTrue(events.contains { $0.contains(#""ev":"activate""#) && $0.contains(#""item":"hud""#) })
        XCTAssertEqual(view.agentUi.hudPopover?.isShown, true)
        XCTAssertEqual(view.agentUi.hudPopover?.behavior, .applicationDefined)
        XCTAssertEqual(view.agentUi.hudPopoverNodeId, "hud.todo")

        // A dock rebuild while open must keep the popover open in place without closing/reopening.
        events.removeAll()
        send(session, view, seq: 2, #"""
        ["set","hud.todo",{"phases":[{"id":"p1","title":"Mail","items":[
          {"id":"1","text":"Trace the request","status":"done"},
          {"id":"2","text":"Diagnose the refusal","status":"done"},
          {"id":"3","text":"Add new-mail notifications","status":"done"},
          {"id":"4","text":"Goldens","status":"active"}
        ]}]}]
        """#)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(view.agentUi.hudPopover?.isShown, true)
        XCTAssertEqual(view.agentUi.hudPopoverNodeId, "hud.todo")
        XCTAssertFalse(
            events.contains { $0.contains(#""ev":"activate""#) },
            "rebuilding the dock must not close and re-activate the open HUD popover"
        )
        if let popoverView = view.agentUi.hudPopover?.contentViewController?.view {
            XCTAssertNotNil(label("Goldens", in: popoverView))
        }

        // Clicking the pill a second time must hide the popover cleanly instead of flickering/reopening.
        events.removeAll()
        try click("Goldens", in: view.dockContainer)
        XCTAssertEqual(view.agentUi.hudPopover?.isShown, false)
        XCTAssertNil(view.agentUi.hudPopoverNodeId)
        XCTAssertEqual(events.filter { $0.contains(#""ev":"activate""#) && $0.contains(#""item":"hud""#) }.count, 1)
    }

    @MainActor
    func testLongWorkingLabelTruncatesWithoutOverlappingHudTodoPill() throws {
        let longStatus = "Waiting for 3 background jobs: AstraStep3NvmeTiersRackAnd404, AstraStep3S3GatewayAndWarmup, AstraStep3PackBlocksAndInline (3 agents: AstraStep3S3GatewayAndWarmup)"
        let longTask = "Wait for 3 agents: AstraStep3S3GatewayAndWarmup, AstraStep3PackBlocksAndInline, AstraStep3NvmeTiersRackAnd404"
        let (view, _) = makeView(#"""
        ["add","act","dock",null,{"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
          {"id":"st","k":"col","p":{"role":"omp.hud.status"},"c":[
            {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
              {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
              {"id":"wk/age","k":"elapsed","p":{"age":2714000,"format":"short"}},
              {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
              {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"\#(longStatus)"}],"role":"omp.working.label"}},
              {"id":"wk/fill","k":"row","p":{"grow":1}},
              {"id":"wk/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                {"id":"wk/stop/k","k":"kbd","p":{"keys":["esc"]}},
                {"id":"wk/stop/t","k":"text","p":{"text":"Stop"}}
              ]}
            ]}
          ]},
          {"id":"hud.todo","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[{"id":"p1","title":"Step 3","items":[
            {"id":"1","text":"Done item","status":"done"},
            {"id":"2","text":"\#(longTask)","status":"active"}
          ]}]}}
        ]}]
        """#, width: 900, height: 400)
        view.layoutSubtreeIfNeeded()

        let statusLabel = try XCTUnwrap(label("Waiting for 3 background jobs", in: view.dockContainer))
        let stopLabel = try XCTUnwrap(label("Stop", in: view.dockContainer))
        let todoLabel = try XCTUnwrap(label("Wait for 3 agents", in: view.dockContainer))

        let statusFrame = view.dockContainer.convert(statusLabel.bounds, from: statusLabel)
        let stopFrame = view.dockContainer.convert(stopLabel.bounds, from: stopLabel)
        let todoFrame = view.dockContainer.convert(todoLabel.bounds, from: todoLabel)

        XCTAssertLessThanOrEqual(statusFrame.maxX, stopFrame.minX + 0.5, "working label must truncate before Stop")
        XCTAssertLessThanOrEqual(stopFrame.maxX, todoFrame.minX + 0.5, "working row must not overlap the HUD todo pill")
        XCTAssertLessThanOrEqual(todoFrame.maxX, view.dockContainer.bounds.maxX + 0.5, "HUD todo pill must stay inside dock")
    }

    @MainActor
    func testHudSummaryFallsBackToPendingThenAllDone() {
        let node = TspNode(id: "c", kind: "checklist", props: ["phases": .array([.object(["id": .string("p"), "items": .array([
            .object(["id": .string("1"), "text": .string("one"), "status": .string("done")]),
            .object(["id": .string("2"), "text": .string("two"), "status": .string("pending")]),
        ])])])], parentId: nil, version: 1, nowMs: 0)
        XCTAssertEqual(TspSurfaceView.checklistHudSummary(TspSurfaceView.checklistPhases(node)).text, "two")
        let done = TspNode(id: "d", kind: "checklist", props: ["items": .array([
            .object(["id": .string("1"), "text": .string("one"), "status": .string("done")]),
            .object(["id": .string("2"), "text": .string("two"), "status": .string("dropped")]),
        ])], parentId: nil, version: 1, nowMs: 0)
        let summary = TspSurfaceView.checklistHudSummary(TspSurfaceView.checklistPhases(done))
        XCTAssertEqual(summary.text, "All done")
        XCTAssertEqual(summary.done, 2, "dropped items count as progress")
    }

    @MainActor
    func testFullChecklistFoldsCompletedPhaseAndTogglesLocally() throws {
        let (view, _) = makeView(#"""
        ["add","t","main",null,{"id":"t","k":"checklist","p":{"mode":"full","phases":[
          {"id":"p1","title":"Wire kinds","items":[{"id":"i1","text":"Add kinds","status":"done"}]},
          {"id":"p2","title":"Migrate","items":[
            {"id":"i5","text":"edit and read","status":"active"},
            {"id":"i7","text":"Record goldens","status":"blocked","note":"waits on the edit renderer"}
          ]}
        ]}}]
        """#)
        XCTAssertNil(label("Add kinds", in: view), "a completed phase folds by default")
        XCTAssertNotNil(label("waits on the edit renderer", in: view), "item notes show under the item")
        XCTAssertNotNil(label("1/1", in: view))
        events.removeAll()
        try click("Wire kinds", in: view)
        view.renderNow()
        XCTAssertNotNil(label("Add kinds", in: view))
        XCTAssertTrue(events.allSatisfy { !$0.contains(#""ev":"toggle""#) }, "phase folds are local")
    }

    @MainActor
    func testReminderListsOpenItemsBehindItsNote() throws {
        let (view, _) = makeView(#"""
        ["add","rm","main",null,{"id":"rm","k":"checklist","p":{"mode":"reminder","note":"reminder 1/3","phases":[{"id":"p2","title":"Migrate","items":[
          {"id":"i4","text":"bash","status":"done"},
          {"id":"i5","text":"edit and read","status":"active"},
          {"id":"i6","text":"grep","status":"pending"}
        ]}]}}]
        """#)
        XCTAssertNotNil(label("2 todos still open", in: view))
        XCTAssertNotNil(label("reminder 1/3", in: view))
        XCTAssertNil(label("grep", in: view))
        try click("2 todos still open", in: view)
        view.renderNow()
        XCTAssertNotNil(label("grep", in: view))
        XCTAssertNil(label("bash", in: view), "the reminder lists only open items")
    }

    // MARK: - thinking

    @MainActor
    func testThinkingRailFoldsRepeatsAndStillRuns() {
        let text = "Setting up the layout.\n\nStill writing axis module...\n\nStill writing axis module...\n\nWriting axis module.\n\n```rust\nfn a() {}\n```\n\n**Checking**"
        let rail = TspSurfaceView.thinkingRail(text, streaming: false)
        XCTAssertEqual(rail.steps.count, 3)
        XCTAssertEqual(rail.steps[1].n, 3, "said again in a row, with or without Still, counts once")
        XCTAssertEqual(rail.steps[1].rest, [4], "a code block attaches to the step before it")
        XCTAssertTrue(rail.steps[2].title)
        XCTAssertEqual(TspSurfaceView.thinkingShown(rail.chunks[rail.steps[1].head]), "Writing axis module...")

        let typing = TspSurfaceView.thinkingRail("Writing axis.\n\nSti", streaming: true)
        XCTAssertEqual(typing.steps.count, 1, "a repeat being typed never flashes a phantom step")
        XCTAssertEqual(typing.hidden, [1])
    }

    @MainActor
    func testFinishedThoughtFoldsToItsHeadAndOpensBehindAGuide() throws {
        let (view, _) = makeView(#"""
        ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"a1.k0","k":"section","p":{"role":"omp.thinking","collapsible":true,"collapsed":true,"head":"a1.k0/head"},"c":[
            {"id":"a1.k0/head","k":"text","p":{"spans":[{"t":"Thought for 2s","s":"muted"}]}},
            {"id":"a1.k0/body","k":"md","p":{"text":"Plain reasoning"}}
          ]},
          {"id":"a1.t","k":"md","p":{"text":"The answer"}}
        ]}]
        """#)
        let head = try XCTUnwrap(label("Thought for 2s", in: view))
        XCTAssertNotNil(head.attributedStringValue.attribute(.obliqueness, at: 0, effectiveRange: nil), "the thought head is italic")
        XCTAssertNil(label("Plain reasoning", in: view))
        try click("Thought for 2s", in: view)
        view.renderNow()
        let body = try XCTUnwrap(label("Plain reasoning", in: view))
        XCTAssertNotNil(body.attributedStringValue.attribute(.obliqueness, at: 0, effectiveRange: nil), "thought prose is italic")
    }

    // MARK: - effort

    @MainActor
    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var out: [T] = []
        if let match = view as? T { out.append(match) }
        for sub in view.subviews { out.append(contentsOf: views(type, in: sub)) }
        return out
    }

    @MainActor
    func testEffortMenuListsSentLevelsAndPersistentReadsAsInfinity() throws {
        let (view, _) = makeView(#"""
        ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
          {"id":"bar/model","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/model/name","k":"text","p":{"text":"Opus"}}]},
          {"id":"bar/effort","k":"row","p":{"role":"omp.composer.effort","actions":{"click":"thinking.cycle"}},"c":[
            {"id":"bar/effort/glyph","k":"effort","p":{"level":"persistent","levels":["auto","low","high","max","persistent"]}}
          ]}
        ]}]
        """#)
        XCTAssertNotNil(label("∞", in: view.dockContainer), "persistent draws the infinity glyph")
        XCTAssertNil(label("persistent", in: view.dockContainer), "no level text beside the glyph")

        try click("∞", in: view.dockContainer)
        let menu = try XCTUnwrap(view.activeOptionMenu)
        XCTAssertEqual(menu.options.map(\.id), ["auto", "low", "high", "max", "persistent"])
        XCTAssertEqual(menu.options.filter(\.isCurrent).map(\.id), ["persistent"])
        XCTAssertEqual(menu.options.last?.label, "∞ persistent")

        events.removeAll()
        menu.onSelect?("auto")
        XCTAssertNil(view.activeOptionMenu)
        XCTAssertTrue(events.contains {
            $0.contains(#""ev":"action""#) && $0.contains(#""act":"thinking.set""#) && $0.contains(#""value":"auto""#)
        })
    }

    @MainActor
    func testModelEffortWithoutLevelsFallsBackToTheFixedLadder() throws {
        let (view, _) = makeView(#"""
        ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
          {"id":"bar/model","k":"row","p":{"role":"omp.composer.model","actions":{"click":"status.model"}},"c":[
            {"id":"bar/model/effort","k":"effort","p":{"level":"auto","role":"omp.composer.model.effort","actions":{"click":"thinking.cycle"}}},
            {"id":"bar/model/name","k":"text","p":{"text":"Opus"}}
          ]}
        ]}]
        """#)
        try click("auto", in: view.dockContainer)
        let menu = try XCTUnwrap(view.activeOptionMenu)
        XCTAssertEqual(menu.options.map(\.id), TspSurfaceView.defaultEffortLevels)
        XCTAssertTrue(menu.options.allSatisfy { !$0.isCurrent }, "auto is off the fixed ladder")
        view.dismissActiveOptionMenu()
    }

    // MARK: - jobs

    @MainActor
    func testJobLinesHangAsATreeAndTheirMenuSendsActs() throws {
        let (view, _) = makeView(#"""
        ["add","act","dock",null,{"id":"act","k":"row","p":{"role":"omp.hud.activity"},"c":[
          {"id":"act/s","k":"text","p":{"role":"omp.hud.status","text":"Working"}}
        ]}],
        ["add","jobs","dock",null,{"id":"jobs","k":"col","p":{"role":"omp.hud.jobs"},"c":[
          {"id":"jobs/j1","k":"row","p":{"role":"omp.hud.job","status":"running","aria":"lint, eslint src","actions":{"click":"jobs.open=j1","menu":[{"id":"jobs.open=j1","label":"Show job details"},{"id":"jobs.cancel=j1","label":"Cancel job","danger":true}]}},"c":[
            {"id":"jobs/j1/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
            {"id":"jobs/j1/dot","k":"text","p":{"role":"omp.hud.job.dot","spans":[]}},
            {"id":"jobs/j1/name","k":"text","p":{"role":"omp.hud.job.name","text":"lint","wrap":"none"}},
            {"id":"jobs/j1/tail","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"eslint src","s":"dim"}],"grow":1}},
            {"id":"jobs/j1/time","k":"elapsed","p":{"role":"omp.hud.job.time","age":65000,"format":"short"}}
          ]},
          {"id":"jobs/j2","k":"row","p":{"role":"omp.hud.job","status":"queued","actions":{"click":"jobs.open=j2"}},"c":[
            {"id":"jobs/j2/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
            {"id":"jobs/j2/dot","k":"text","p":{"role":"omp.hud.job.dot.queued","spans":[]}},
            {"id":"jobs/j2/name","k":"text","p":{"role":"omp.hud.job.name","text":"tests"}},
            {"id":"jobs/j2/tail","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"queued","s":"dim"}],"grow":1}},
            {"id":"jobs/j2/time","k":"elapsed","p":{"role":"omp.hud.job.time","age":1000,"format":"short"}}
          ]},
          {"id":"jobs/more","k":"row","p":{"role":"omp.hud.job.more","actions":{"click":"jobs.open"}},"c":[
            {"id":"jobs/more/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
            {"id":"jobs/more/t","k":"text","p":{"spans":[{"t":"+3 more","s":"dim"}]}}
          ]}
        ]}]
        """#)
        let dock = view.dockContainer
        for text in ["lint", "eslint src", "tests", "+3 more"] {
            XCTAssertNotNil(label(text, in: dock), "job lines show \(text)")
        }
        XCTAssertEqual(views(TspJobHookView.self, in: dock).map(\.last), [false, false, true], "the last line bends into an elbow")
        XCTAssertEqual(views(TspJobDotView.self, in: dock).map(\.queued), [false, true])
        let lines = views(TspJobLineView.self, in: dock)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines.allSatisfy { $0.frame.height == TspSurfaceView.hudJobLineHeight }, "one compact line each")
        let name = try XCTUnwrap(label("lint", in: dock))
        let time = try XCTUnwrap(label("1m", in: dock))
        XCTAssertGreaterThan(time.convert(time.bounds, to: dock).minX, name.convert(name.bounds, to: dock).maxX)

        events.removeAll()
        try click("lint", in: dock)
        XCTAssertTrue(events.contains { $0.contains(#""act":"jobs.open""#) && $0.contains(#""value":"j1""#) })

        var cursor: NSView? = name
        while let current = cursor, !(current is TspInteractiveBox) { cursor = current.superview }
        let box = try XCTUnwrap(cursor as? TspInteractiveBox)
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let menu = try XCTUnwrap(box.menu(for: rightClick))
        XCTAssertEqual(menu.items.map(\.title), ["Show job details", "Cancel job"])
        let danger = try XCTUnwrap(menu.items[1].attributedTitle)
        XCTAssertEqual(danger.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TspPalette.error)
        XCTAssertNil(menu.items[0].attributedTitle, "only the danger item is red")

        events.removeAll()
        menu.performActionForItem(at: 1)
        XCTAssertTrue(events.contains { $0.contains(#""act":"jobs.cancel""#) && $0.contains(#""value":"j1""#) })
    }

    // MARK: - errors

    @MainActor
    func testErrorCardActionsSendTheirActs() throws {
        let (view, _) = makeView(#"""
        ["add","e","main",null,{"id":"e","k":"card","p":{"key":"error","role":"omp.error","tone":"error","head":"e/head"},"c":[
          {"id":"e/head","k":"row","p":{"gap":"sm"},"c":[{"id":"e/head/0","k":"text","p":{"spans":[{"t":"Request failed","s":"error strong"}]}}]},
          {"id":"e/1","k":"text","p":{"role":"omp.error.message","spans":[{"t":"upstream overloaded","s":"mono"}],"wrap":"word","lines":8}},
          {"id":"e/actions","k":"row","p":{"gap":"sm","role":"omp.error.actions"},"c":[
            {"id":"e/actions/retry","k":"row","p":{"gap":"xs","role":"omp.error.action","actions":{"click":"retry"}},"c":[{"id":"e/actions/retry/0","k":"text","p":{"text":"Retry"}}]},
            {"id":"e/actions/copy","k":"row","p":{"gap":"xs","role":"omp.error.action","actions":{"click":"copy-error"}},"c":[{"id":"e/actions/copy/0","k":"text","p":{"text":"Copy error"}}]}
          ]}
        ]}]
        """#)
        XCTAssertNotNil(label("Request failed", in: view))
        XCTAssertEqual(try XCTUnwrap(label("upstream overloaded", in: view)).maximumNumberOfLines, 8)
        events.removeAll()
        try click("Retry", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""ev":"action""#) && $0.contains(#""act":"retry""#) })
    }

    // MARK: - toasts

    @MainActor
    private func floatingToast(in view: NSView) -> TspToastView? {
        view.subviews.compactMap { $0 as? TspToastView }.first
    }

    @MainActor
    func testToastFloatsAboveTheDockInsteadOfTheTranscript() throws {
        let (view, session) = makeView(#"["add","old","main",null,{"id":"old","k":"toast","p":{"text":"Snapshot notice","ttl":2400}}]"#)
        XCTAssertNil(floatingToast(in: view), "a toast already present when the surface opens stays quiet")

        send(session, view, seq: 2, #"["add","t1","layer",null,{"id":"t1","k":"toast","p":{"text":"ShellAudit finished","sub":"3 findings · 38.1s","ttl":6000}}]"#)
        let toast = try XCTUnwrap(floatingToast(in: view))
        XCTAssertNotNil(label("ShellAudit finished", in: toast))
        XCTAssertNotNil(label("3 findings", in: toast))
        XCTAssertNil(label("ShellAudit finished", in: view.mainScrollView), "a toast takes no transcript space")
        XCTAssertNil(toast.hitTest(NSPoint(x: toast.frame.midX, y: toast.frame.midY)), "clicks pass through the bubble")

        send(session, view, seq: 3, #"["add","c","main",null,{"id":"c","k":"toast","p":{"text":"Copied to clipboard"}}]"#)
        XCTAssertNotNil(label("ShellAudit finished", in: try XCTUnwrap(floatingToast(in: view))), "copy receipts stay suppressed")

        send(session, view, seq: 4, #"["del","t1"]"#)
        XCTAssertNil(floatingToast(in: view), "deleting the toast node dismisses it")
    }

    @MainActor
    func testToastTtlDismissesAndActionSendsEvent() throws {
        let (view, session) = makeView("")
        send(session, view, seq: 2, #"["add","r","main",null,{"id":"r","k":"toast","p":{"text":"Thinking blocks: hidden","ttl":50,"role":"omp.toast.status"}}]"#)
        XCTAssertNotNil(floatingToast(in: view))
        let gone = expectation(description: "ttl")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { gone.fulfill() }
        wait(for: [gone], timeout: 2)
        XCTAssertNil(floatingToast(in: view), "the toast hides after its ttl")

        send(session, view, seq: 3, #"["add","r1","main",null,{"id":"r1","k":"toast","p":{"text":"Rewound 2 turns","action":"undo"}}]"#)
        let toast = try XCTUnwrap(floatingToast(in: view))
        events.removeAll()
        try click("Undo", in: toast)
        XCTAssertTrue(events.contains { $0.contains(#""ev":"action""#) && $0.contains(#""act":"undo""#) })
        XCTAssertNil(floatingToast(in: view), "acting on the toast dismisses it")
    }

    @MainActor
    func testToastStayIsCappedByTtl() {
        func node(_ props: [String: TspValue]) -> TspNode {
            TspNode(id: "t", kind: "toast", props: props, parentId: nil, version: 1, nowMs: 0)
        }
        XCTAssertEqual(TspSurfaceView.toastStayMs(node(["text": .string("a")])), 2200)
        XCTAssertEqual(TspSurfaceView.toastStayMs(node(["text": .string("a"), "tone": .string("error"), "ttl": .number(9000)])), 5200)
        XCTAssertEqual(TspSurfaceView.toastStayMs(node(["text": .string("a"), "ttl": .number(1000)])), 1000)
        XCTAssertEqual(TspSurfaceView.toastStayMs(node(["text": .string("a"), "action": .string("undo")])), 6000)
    }

    @MainActor
    func testStreamingThinkingKeepsMutedItalicAcrossRevealTicks() throws {
        let (view, session) = makeView(#"["add","u1","main",null,{"id":"u1","k":"md","p":{"text":"hello"}}]"#)
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        send(session, view, seq: 2, #"""
        ["add","th","main",null,{"id":"th","k":"section","p":{"role":"omp.thinking.live","head":"th/h","collapsible":true,"collapsed":false},"c":[
          {"id":"th/h","k":"text","p":{"text":"Thinking"}},
          {"id":"th/m","k":"md","p":{"stream":true,"text":"Checking the streaming markdown renderer for color flicker."}}
        ]}]
        """#)

        func findStreaming(in root: NSView) -> TspStreamingMarkdownView? {
            if let s = root as? TspStreamingMarkdownView { return s }
            for sub in root.subviews { if let found = findStreaming(in: sub) { return found } }
            return nil
        }
        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }

        let streaming = try XCTUnwrap(findStreaming(in: view))
        let settled = expectation(description: "reveal ticks")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { settled.fulfill() }
        wait(for: [settled], timeout: 2)

        XCTAssertFalse(streaming.displayedText.isEmpty, "streaming thinking view should reveal text on timer ticks")
        let renderedLabels = allLabels(in: streaming).filter { !$0.attributedStringValue.string.isEmpty }
        XCTAssertFalse(renderedLabels.isEmpty)
        for lbl in renderedLabels {
            let attr = lbl.attributedStringValue
            let color = attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            let obliqueness = (attr.attribute(.obliqueness, at: 0, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
            XCTAssertEqual(color, TspPalette.muted, "streaming thinking text must stay muted, never flash white")
            XCTAssertGreaterThan(obliqueness, 0.05, "streaming thinking text must stay italic across reveal ticks")
        }
        window.contentView = nil
    }

    @MainActor
    func testExpiredToolHeadSetsStrikethroughOnIcon() throws {
        let (view, _) = makeView(#"""
        ["add","t1","main",null,{"id":"t1","k":"tool","p":{"name":"wait","title":"wait","status":"done","expired":true}}],
        ["add","t2","main",null,{"id":"t2","k":"tool","p":{"name":"wait","title":"wait","status":"done"}}]
        """#)
        view.layoutSubtreeIfNeeded()

        func findIcons(in root: NSView) -> [TspAlignedIconView] {
            var out: [TspAlignedIconView] = []
            if let iv = root as? TspAlignedIconView { out.append(iv) }
            for sub in root.subviews { out.append(contentsOf: findIcons(in: sub)) }
            return out
        }

        let icons = findIcons(in: view)
        XCTAssertEqual(icons.count, 2)
        XCTAssertTrue(icons[0].strikethrough, "expired tool icon must draw a strikethrough")
        XCTAssertFalse(icons[1].strikethrough, "non-expired tool icon must not draw a strikethrough")
    }

    @MainActor
    func testEditorActionsOutsideCommitsOnCompletedOutsideClick() throws {
        let (view, _) = makeView(#"""
        ["add","u1","main",null,{"id":"u1","k":"md","p":{"text":"Prompt"}}],
        ["add","ask","dock",null,{"id":"ask","k":"col","p":{"role":"omp.editor.ask"},"c":[
          {"id":"note","k":"editor","p":{"text":"my note","cursor":7,"actions":{"outside":"note.save"}}},
          {"id":"submit","k":"button","p":{"label":"Submit","actions":{"click":"ask.submit"}}}
        ]}],
        ["focus","note"]
        """#)
        events.removeAll()

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        func makeMouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )!
        }

        let editorRect = view.nativeEditorBox.convert(view.nativeEditorBox.bounds, to: nil)
        let insidePt = NSPoint(x: editorRect.midX, y: editorRect.midY)
        let outsideEmptyPt = NSPoint(x: 20, y: 380)

        // 1. Click inside editor does not fire outside.
        view.handleEditorOutsideMouseDown(makeMouse(.leftMouseDown, at: insidePt))
        view.handleEditorOutsideMouseUp(makeMouse(.leftMouseUp, at: insidePt))
        XCTAssertTrue(events.isEmpty)

        // 2. Drag starting inside editor and releasing outside does not fire outside.
        view.handleEditorOutsideMouseDown(makeMouse(.leftMouseDown, at: insidePt))
        view.handleEditorOutsideMouseUp(makeMouse(.leftMouseUp, at: outsideEmptyPt))
        XCTAssertTrue(events.isEmpty)

        // 3. Drag outside (>6pt) does not fire outside.
        view.handleEditorOutsideMouseDown(makeMouse(.leftMouseDown, at: outsideEmptyPt))
        view.handleEditorOutsideMouseUp(makeMouse(.leftMouseUp, at: NSPoint(x: outsideEmptyPt.x + 30, y: outsideEmptyPt.y)))
        XCTAssertTrue(events.isEmpty)

        // 4. Completed click outside fires actions.outside on mouseUp.
        view.handleEditorOutsideMouseDown(makeMouse(.leftMouseDown, at: outsideEmptyPt))
        XCTAssertTrue(events.isEmpty, "plain outside click waits for mouseUp")
        view.handleEditorOutsideMouseUp(makeMouse(.leftMouseUp, at: outsideEmptyPt))
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].contains(#""act":"note.save""#), "expected note.save action, got \(events[0])")

        // 5. Clicking an interactive control outside fires actions.outside immediately on mouseDown.
        events.removeAll()
        func findInteractive(in root: NSView, id: String) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let found = findInteractive(in: sub, id: id) { return found } }
            return nil
        }
        let submitView = try XCTUnwrap(findInteractive(in: view, id: "tsp:submit"))
        let submitRect = submitView.convert(submitView.bounds, to: nil)
        let submitPt = NSPoint(x: submitRect.midX, y: submitRect.midY)
        view.handleEditorOutsideMouseDown(makeMouse(.leftMouseDown, at: submitPt))
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].contains(#""act":"note.save""#))

        window.contentView = nil
    }

    @MainActor
    func testModalOverlayDismissesOnOutsideClickAndIgnoresInsideClick() throws {
        let (view, session) = makeView(#"""
        ["add","u1","main",null,{"id":"u1","k":"md","p":{"text":"Prompt"}}],
        ["add","jobs","layer",null,{"id":"jobs","k":"overlay","p":{"modal":true,"anchor":"center","size":"lg"},"c":[
          {"id":"jobs/title","k":"text","p":{"text":"Final Waves 7 and 8"}}
        ]}]
        """#, width: 900, height: 700)
        events.removeAll()

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        func makeMouseDown(at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )!
        }

        let overlayView = try XCTUnwrap(view.layerHost.subviews.first)
        let insideRect = overlayView.convert(overlayView.bounds, to: nil)
        let insidePadPt = NSPoint(x: insideRect.minX + 2, y: insideRect.minY + 2)
        let outsidePt = NSPoint(x: 8, y: 8)

        // 1. Clicking non-interactive space inside the modal overlay must not dismiss it,
        //    even when `mouseDown` bubbles up the responder chain to `layerHost`.
        let insideHit = view.hitTest(view.convert(insidePadPt, from: nil))
        XCTAssertNotNil(insideHit)
        XCTAssertFalse(insideHit === view.layerHost)
        overlayView.mouseDown(with: makeMouseDown(at: insidePadPt))
        XCTAssertTrue(events.isEmpty, "inside click should not dismiss overlay, got \(events)")

        // 2. Clicking the backdrop outside the modal overlay sends Esc (0x1B).
        let outsideHit = view.hitTest(view.convert(outsidePt, from: nil))
        XCTAssertTrue(outsideHit === view.layerHost)
        outsideHit?.mouseDown(with: makeMouseDown(at: outsidePt))
        XCTAssertEqual(events, ["\u{1B}"])

        // 3. Modal overlay with an esc action in `actions` dispatches that action instead of raw Esc.
        send(session, view, seq: 2, #"""
        ["del","jobs"],
        ["add","ov2","layer",null,{"id":"ov2","k":"overlay","p":{"modal":true,"actions":[{"id":"jobs.close","keys":["esc"]}]},"c":[
          {"id":"ov2/t","k":"text","p":{"text":"Jobs"}}
        ]}]
        """#)
        events.removeAll()
        view.layerHost.mouseDown(with: makeMouseDown(at: outsidePt))
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].contains(#""act":"jobs.close""#), "expected jobs.close, got \(events[0])")

        // 4. Explicit `actions.outside: false` opts out of outside-click dismissal.
        send(session, view, seq: 3, #"""
        ["del","ov2"],
        ["add","ov3","layer",null,{"id":"ov3","k":"overlay","p":{"modal":true,"actions":{"outside":false}},"c":[
          {"id":"ov3/t","k":"text","p":{"text":"Locked"}}
        ]}]
        """#)
        events.removeAll()
        view.layerHost.mouseDown(with: makeMouseDown(at: outsidePt))
        XCTAssertTrue(events.isEmpty, "explicit outside:false should not dismiss, got \(events)")
    }
}
