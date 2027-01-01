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

        // Re-open, then verify occlusion (e.g. tab switch) closes it cleanly without leaking monitors.
        try click("Goldens", in: view.dockContainer)
        XCTAssertEqual(view.agentUi.hudPopover?.isShown, true)
        XCTAssertNotNil(view.agentUi.hudPopoverMouseMonitor)
        XCTAssertNotNil(view.agentUi.hudPopoverKeyMonitor)
        view.setOccluded(true)
        XCTAssertEqual(view.agentUi.hudPopover?.isShown, false)
        XCTAssertNil(view.agentUi.hudPopoverMouseMonitor)
        XCTAssertNil(view.agentUi.hudPopoverKeyMonitor)
        view.setOccluded(false)

        // Verify HUD pill task text and count share identical font size/family and tail-ellipsis truncation.
        let taskLbl = try XCTUnwrap(label("Goldens", in: view.dockContainer))
        let countLbl = try XCTUnwrap(label("3/4", in: view.dockContainer))
        let taskFont = taskLbl.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let countFont = countLbl.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(taskFont?.pointSize, countFont?.pointSize)
        XCTAssertEqual(taskFont?.fontName, countFont?.fontName)
        let para = taskLbl.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(para?.lineBreakMode, .byTruncatingTail)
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

    // MARK: - Agents Tray (`omp.tray`) & Work Tape (`omp.overlay.tape` / `omp.tape`)

    @MainActor
    private func makeMountedWindow(for view: TspSurfaceView, width: CGFloat = 900, height: CGFloat = 700) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = view
        view.isActivePaneProvider = { true }
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor
    private func makeKeyEvent(
        keyCode: UInt16,
        chars: String = "",
        ignoringMods: String = "",
        mods: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: mods,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: ignoringMods,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    @MainActor
    func testAuthoritativeHelloAdvertisesTrayFeature() {
        var replies: [String] = []
        let session = TspSession(role: .authoritative) { data in
            replies.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("tray"))
        XCTAssertTrue(replies.contains { $0.contains(#""r":"hello""#) && $0.contains(#""tray""#) }, "hello reply must advertise tray: \(replies)")
    }

    @MainActor
    func testTrayKeyboardNavigationBatchActionsMenuAndScrollReveal() throws {
        // 4 cards in a 520pt pane so card 4 starts offscreen horizontally.
        let trayOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":true,"batch":true,"focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running","tone":"accent","switchModel":true,"actions":{"menu":[{"id":"tray.model=a1","label":"Switch model"},{"id":"tray.stop=a1","label":"Stop turn"},{"id":"tray.kill=a1","label":"Kill","danger":true}]}},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[
              {"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"RefactorAuth"}},
              {"id":"c1.t","k":"elapsed","p":{"role":"omp.tray.time","age":12000}}
            ]},
            {"id":"c1.d","k":"text","p":{"role":"omp.tray.doing","text":"Editing auth.ts"}}
          ]},
          {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"queued","tone":"accent","switchModel":false,"actions":{"menu":[{"id":"tray.kill=a2","label":"Kill","danger":true}]}},"c":[
            {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[
              {"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"RunTests"}}
            ]}
          ]},
          {"id":"c3","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a3","status":"running","tone":"accent","switchModel":true,"look":false,"actions":{"click":"tray.open=a3"}},"c":[
            {"id":"c3.h","k":"row","p":{"role":"omp.tray.head"},"c":[
              {"id":"c3.n","k":"text","p":{"role":"omp.tray.name","text":"RemoteWorker"}}
            ]}
          ]},
          {"id":"c4","k":"col","p":{"role":"omp.tray.card","item":"done","ref":"done:rollup","status":"done","tone":"muted"},"c":[
            {"id":"c4.h","k":"row","p":{"role":"omp.tray.head"},"c":[
              {"id":"c4.n","k":"text","p":{"role":"omp.tray.name","text":"3 finished"}}
            ]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
        ]}],
        ["focus","input"]
        """#
        let (view, session) = makeView(trayOps, width: 520, height: 600)
        let window = makeMountedWindow(for: view, width: 520, height: 600)
        _ = window

        // Re-trigger focus increment now that view is mounted in a window.
        send(session, view, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)
        XCTAssertEqual(view.agentUi.trayModeHintLabel?.isHidden, false)
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a1")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView)

        // Arrow right moves focus across cards and scrolls offscreen card 4 into view.
        let right = try makeKeyEvent(keyCode: 0x7C, chars: "\u{F703}", ignoringMods: "\u{F703}")
        let left = try makeKeyEvent(keyCode: 0x7B, chars: "\u{F702}", ignoringMods: "\u{F702}")
        let space = try makeKeyEvent(keyCode: 0x31, chars: " ", ignoringMods: " ")
        let enter = try makeKeyEvent(keyCode: 0x24, chars: "\r", ignoringMods: "\r")
        let esc = try makeKeyEvent(keyCode: 0x35, chars: "\u{1B}", ignoringMods: "\u{1B}")

        view.nativeEditorView.keyDown(with: right) // a2
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a2")
        view.nativeEditorView.keyDown(with: right) // a3
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a3")
        view.nativeEditorView.keyDown(with: right) // done:rollup (offscreen initially)
        XCTAssertEqual(view.agentUi.trayFocusedRef, "done:rollup")
        let stripScroll = try XCTUnwrap(view.agentUi.trayStripScrollView)
        XCTAssertGreaterThan(stripScroll.contentView.bounds.origin.x, 0, "arrowing to offscreen card must scroll strip")

        // Space on `done` rollup card is swallowed as no-op and does not select or type into editor.
        view.nativeEditorView.keyDown(with: space)
        XCTAssertTrue(view.agentUi.traySelectedRefs.isEmpty)
        XCTAssertEqual(view.nativeEditorView.string, "")

        // Enter on `a3` (look: false) emits its primary action (`tray.open=a3`).
        view.nativeEditorView.keyDown(with: left) // a3
        events.removeAll()
        view.nativeEditorView.keyDown(with: enter)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.open""#) && $0.contains(#""value":"a3""#) })

        // Select a1 (switchModel: true, hasStop: true) -> batch bar appears without producer frame!
        view.nativeEditorView.keyDown(with: left) // a2
        view.nativeEditorView.keyDown(with: left) // a1
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a1")
        view.nativeEditorView.keyDown(with: space)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.agentUi.traySelectedRefs, ["a1"])
        XCTAssertNotNil(label("1 selected", in: view))

        // With only a1 selected, Switch model and Stop turn are both enabled.
        events.removeAll()
        try click("Switch model", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.batch.model""#) && $0.contains(#"[\"a1\"]"#) }, "got \(events)")
        events.removeAll()
        try click("Stop turn", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.batch.stop""#) && $0.contains(#"[\"a1\"]"#) }, "got \(events)")

        // Also select a2 (switchModel: false) -> Switch model becomes disabled and emits nothing; Steer emits ["a1","a2"].
        view.nativeEditorView.keyDown(with: right) // a2
        view.nativeEditorView.keyDown(with: space)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.agentUi.traySelectedRefs, ["a1", "a2"])
        XCTAssertNotNil(label("2 selected", in: view))

        events.removeAll()
        let disabledSwitchField = try XCTUnwrap(label("Switch model", in: view))
        let disabledSwitchBox = try XCTUnwrap(disabledSwitchField.superview as? TspInteractiveBox)
        XCTAssertNil(disabledSwitchBox.onClick, "disabled Switch model button must not have a click handler")
        let disabledMouseDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        disabledSwitchBox.mouseDown(with: disabledMouseDown)
        XCTAssertTrue(events.isEmpty, "clicking disabled Switch model must emit nothing, got \(events)")

        events.removeAll()
        try click("Steer", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.batch.steer""#) && $0.contains(#"[\"a1\",\"a2\"]"#) }, "got \(events)")

        // Per-agent Switch model via card's shared NSMenu.
        let card1View = try XCTUnwrap(view.agentUi.trayCardViewsByRef["a1"])
        let card1Box = try XCTUnwrap(card1View.superview as? TspInteractiveBox)
        let menuEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let contextMenu = try XCTUnwrap(card1Box.menu(for: menuEvent))
        let switchItem = try XCTUnwrap(contextMenu.items.first { $0.title == "Switch model" })
        events.removeAll()
        _ = switchItem.target?.perform(switchItem.action, with: switchItem)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.model""#) && $0.contains(#""value":"a1""#) })

        // Clear button removes batch bar without producer frame (match exact "Clear", not "Clear done").
        let clearField = try XCTUnwrap(labels(in: view).first { $0.stringValue == "Clear" && !$0.isHiddenOrHasHiddenAncestor })
        let clearBox = try XCTUnwrap(clearField.superview as? TspInteractiveBox)
        let clearClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        clearBox.onClick?(clearClick)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.agentUi.traySelectedRefs.isEmpty)
        XCTAssertNil(label("selected", in: view))

        // Enter on lookable card a2 toggles peek (`tray.peek=a2`).
        events.removeAll()
        view.nativeEditorView.keyDown(with: enter)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.peek""#) && $0.contains(#""value":"a2""#) })

        // Layered Esc unwind: selection -> peek -> tray mode.
        view.nativeEditorView.keyDown(with: space) // select a2
        view.renderNow()
        send(session, view, seq: 3, #"["set","tray",{"peek":"a2"}]"#)
        XCTAssertEqual(view.agentUi.traySelectedRefs, ["a2"])
        XCTAssertEqual(view.agentUi.trayPeekRef, "a2")

        // Esc 1: clears selection.
        view.nativeEditorView.keyDown(with: esc)
        view.renderNow()
        XCTAssertTrue(view.agentUi.traySelectedRefs.isEmpty)
        XCTAssertTrue(view.agentUi.trayModeActive)

        // Esc 2: closes peek (`tray.peek=`).
        events.removeAll()
        view.nativeEditorView.keyDown(with: esc)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.peek""#) && $0.contains(#""value":"""#) })
        send(session, view, seq: 4, #"["set","tray",{"peek":null}]"#)

        // Non-printable function key (e.g. F5) does NOT exit tray mode.
        let f5 = try makeKeyEvent(keyCode: 0x60, chars: "\u{F708}", ignoringMods: "\u{F708}")
        view.nativeEditorView.keyDown(with: f5)
        XCTAssertTrue(view.agentUi.trayModeActive)

        // Esc 3: exits tray mode and hides the keyboard hint in place.
        view.nativeEditorView.keyDown(with: esc)
        XCTAssertFalse(view.agentUi.trayModeActive)
        XCTAssertEqual(view.agentUi.trayModeHintLabel?.isHidden, true)

        // Re-enter tray mode, then printable typing exits tray mode and enters composer.
        send(session, view, seq: 5, #"["set","tray",{"focus":3}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)
        let letterH = try makeKeyEvent(keyCode: 0x04, chars: "h", ignoringMods: "h")
        view.nativeEditorView.keyDown(with: letterH)
        XCTAssertFalse(view.agentUi.trayModeActive)
        XCTAssertEqual(view.nativeEditorView.string, "h")
    }

    @MainActor
    func testTrayClearDoneHiddenWhenOnlyDoneRollupRemains() throws {
        let trayOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":true,"main":"idle"},"c":[
          {"id":"c_done","k":"col","p":{"role":"omp.tray.card","item":"done","ref":"done","status":"done","tone":"muted","count":4},"c":[
            {"id":"c_done.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c_done.n","k":"text","p":{"role":"omp.tray.name","text":"4 more done"}}]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}]
        """#
        let (view, session) = makeView(trayOps, width: 640, height: 480)
        _ = makeMountedWindow(for: view, width: 640, height: 480)

        // Rollup-only tray: omp ignores tray.dismiss_all on item == "done", so Clear done stays hidden.
        XCTAssertNil(labels(in: view).first { $0.stringValue == "Clear done" && !$0.isHiddenOrHasHiddenAncestor })

        // Adding a running agent alongside the rollup still leaves nothing dismissible.
        send(session, view, seq: 2, #"["add","c_run","tray","c_done",{"id":"c_run","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[{"id":"c_run.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c_run.n","k":"text","p":{"role":"omp.tray.name","text":"Worker"}}]}]}]"#)
        XCTAssertNil(labels(in: view).first { $0.stringValue == "Clear done" && !$0.isHiddenOrHasHiddenAncestor })

        // Once the individual agent finishes, Clear done appears.
        send(session, view, seq: 3, #"["set","c_run",{"status":"done"}]"#)
        XCTAssertNotNil(labels(in: view).first { $0.stringValue == "Clear done" && !$0.isHiddenOrHasHiddenAncestor })

        // Removing the finished agent (leaving only the rollup again) hides Clear done.
        send(session, view, seq: 4, #"["del","c_run"]"#)
        XCTAssertNil(labels(in: view).first { $0.stringValue == "Clear done" && !$0.isHiddenOrHasHiddenAncestor })
    }

    @MainActor
    func testTrayRefreshPreservesStateAndEmptyReappearDoesNotReenterTrayMode() throws {
        let trayOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","batch":true,"focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"Alpha"}}]}
          ]},
          {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"running"},"c":[
            {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"Beta"}}]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (view, session) = makeView(trayOps, width: 640, height: 600)
        _ = makeMountedWindow(for: view, width: 640, height: 600)

        send(session, view, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)
        let space = try makeKeyEvent(keyCode: 0x31, chars: " ", ignoringMods: " ")
        view.nativeEditorView.keyDown(with: space) // select a1
        view.renderNow()
        XCTAssertEqual(view.agentUi.traySelectedRefs, ["a1"])

        // Live refresh where a1 completes -> a1 pruned from selection, focus preserved.
        send(session, view, seq: 3, #"["set","c1",{"status":"done"}]"#)
        XCTAssertTrue(view.agentUi.traySelectedRefs.isEmpty)
        XCTAssertTrue(view.agentUi.trayModeActive)

        // Tray empties (hidden: true) on the same surface -> tray mode resets, focusCounter preserved.
        send(session, view, seq: 4, #"["set","tray",{"hidden":true}]"#)
        XCTAssertFalse(view.agentUi.trayModeActive)
        XCTAssertEqual(view.agentUi.trayFocusCounter, 2)

        // Tray reappears with same focus counter (2) -> must NOT spontaneously re-enter tray mode!
        send(session, view, seq: 5, #"["set","tray",{"hidden":false,"focus":2}]"#)
        XCTAssertFalse(view.agentUi.trayModeActive)

        // Horizontal strip scroll offset survives a live producer frame update when cards overflow.
        let narrowView = TspSurfaceView(session: session)
        _ = makeMountedWindow(for: narrowView, width: 320, height: 500)
        let stripScroll = try XCTUnwrap(narrowView.agentUi.trayStripScrollView)
        stripScroll.contentView.scroll(to: NSPoint(x: 80, y: 0))
        stripScroll.reflectScrolledClipView(stripScroll.contentView)
        XCTAssertEqual(stripScroll.contentView.bounds.origin.x, 80, accuracy: 1)
        send(session, narrowView, seq: 6, #"["set","c2",{"status":"queued"}]"#)
        let restoredScroll = try XCTUnwrap(narrowView.agentUi.trayStripScrollView)
        XCTAssertEqual(restoredScroll.contentView.bounds.origin.x, 80, accuracy: 1, "strip scrollX must survive live refresh")
    }

    @MainActor
    func testWorkTapeGeometryInPlaceRefreshPruningAndEscape() throws {
        let tapeOps = #"""
        ["add","ov","layer",null,{"id":"ov","k":"overlay","p":{"role":"omp.overlay.tape","size":"full","modal":true},"c":[
          {"id":"tape","k":"col","p":{"role":"omp.tape","start":1000,"now":1000,"follow":true},"c":[
            {"id":"l1","k":"row","p":{"role":"omp.tape.lane","ref":"a1","name":"Planner","kind":"agent","status":"running","meta":"claude-opus"},"c":[
              {"id":"s1","k":"row","p":{"role":"omp.tape.span","t0":1000,"state":"run","label":"read","target":"plan.md"},"c":[
                {"id":"cmd1","k":"row","p":{"role":"omp.tape.cmd","t0":1000,"state":"run","label":"read"}}
              ]}
            ]}
          ]}
        ]}]
        """#
        let (view, session) = makeView(tapeOps, width: 900, height: 600)
        _ = makeMountedWindow(for: view, width: 900, height: 600)

        let tapeView = try XCTUnwrap(view.tapeViewCache["ov"])
        XCTAssertTrue(view.layerHost.subviews.first === tapeView)

        // start == now guard: finite non-NaN 4pt pill and finite playhead.
        let canvas = tapeView.canvasView
        XCTAssertEqual(canvas.laneLayouts.count, 1)
        let firstSpanRect = try XCTUnwrap(canvas.laneLayouts.first?.spans.first?.rect)
        XCTAssertFalse(firstSpanRect.origin.x.isNaN)
        XCTAssertFalse(firstSpanRect.width.isNaN)
        XCTAssertGreaterThanOrEqual(firstSpanRect.width, 4)
        XCTAssertFalse(canvas.playheadX.isNaN)

        // Periodic refresh updates TspTapeView in place (same view identity) and extends running span to new `now`.
        send(session, view, seq: 2, #"""
        ["set","tape",{"now":11000}],
        ["add","l2","tape",null,{"id":"l2","k":"row","p":{"role":"omp.tape.lane","ref":"j1","name":"xcodebuild","kind":"job","status":"done","meta":"exit 0"},"c":[
          {"id":"s2","k":"row","p":{"role":"omp.tape.span","t0":2000,"t1":8000,"state":"ok","label":"test"}}
        ]}]
        """#)
        XCTAssertTrue(view.tapeViewCache["ov"] === tapeView, "Work Tape must update in place without recreating TspTapeView")
        XCTAssertEqual(canvas.laneLayouts.count, 2)
        let updatedRunningSpan = try XCTUnwrap(canvas.laneLayouts[0].spans.first?.rect)
        XCTAssertGreaterThan(updatedRunningSpan.width, 50)

        // Clicking a lane emits `fleet.open=<ref>`.
        let lane2Pt = canvas.convert(NSPoint(x: 40, y: canvas.laneLayouts[1].rowRect.midY), to: nil)
        let laneClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: lane2Pt, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        events.removeAll()
        canvas.mouseDown(with: laneClick)
        XCTAssertTrue(events.contains { $0.contains(#""act":"fleet.open""#) && $0.contains(#""value":"j1""#) }, "got \(events)")

        // Ghostty-responder Escape emits `fleet.tape=off` targeting the `omp.tape` node (where omp binds `onAction`), not `omp.overlay.tape`.
        events.removeAll()
        XCTAssertTrue(view.handleTopmostTapeEscape())
        XCTAssertTrue(events.contains { $0.contains(#""id":"tape""#) && $0.contains(#""act":"fleet.tape""#) && $0.contains(#""value":"off""#) }, "escape must target omp.tape node, got \(events)")

        // Close button also emits `fleet.tape=off` targeting the `omp.tape` node.
        events.removeAll()
        try click("Close", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""id":"tape""#) && $0.contains(#""act":"fleet.tape""#) && $0.contains(#""value":"off""#) }, "close button must target omp.tape node, got \(events)")

        // Outside-click on the dimmed backdrop around Work Tape also emits `fleet.tape=off` targeting `omp.tape` (not raw ESC).
        events.removeAll()
        let backdropClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 4, y: 4), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        view.layerHost.mouseDown(with: backdropClick)
        XCTAssertTrue(events.contains { $0.contains(#""id":"tape""#) && $0.contains(#""act":"fleet.tape""#) && $0.contains(#""value":"off""#) }, "backdrop click must target omp.tape node with fleet.tape=off, got \(events)")

        // Replacing Work Tape directly with a picker prunes `tapeViewCache` and disables `handleTopmostTapeEscape`.
        send(session, view, seq: 3, #"""
        ["del","ov"],
        ["add","pk","layer",null,{"id":"pk","k":"picker","p":{"title":"Hub","modal":true},"c":[]}]
        """#)
        XCTAssertTrue(view.tapeViewCache.isEmpty, "stale TspTapeView must be pruned when replaced by picker")
        XCTAssertFalse(view.handleTopmostTapeEscape(), "Escape must not fire fleet.tape=off for non-Tape modal")
    }

    @MainActor
    func testBackgroundSplitTrayFocusDoesNotStealActiveSplitOrShowRingOnFailedHandoff() throws {
        final class RefusingResponderView: NSView {
            override var acceptsFirstResponder: Bool { true }
            override func resignFirstResponder() -> Bool { false }
        }

        let paneOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"Worker"}}]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (activeView, _) = makeView(paneOps, width: 450, height: 600)
        let (bgView, bgSession) = makeView(paneOps, width: 450, height: 600)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        activeView.frame = NSRect(x: 0, y: 0, width: 450, height: 600)
        bgView.frame = NSRect(x: 450, y: 0, width: 450, height: 600)
        root.addSubview(activeView)
        root.addSubview(bgView)
        window.contentView = root
        activeView.isActivePaneProvider = { true }
        bgView.isActivePaneProvider = { false }
        activeView.renderNow()
        bgView.renderNow()
        window.makeFirstResponder(activeView.nativeEditorView)
        XCTAssertTrue(window.firstResponder === activeView.nativeEditorView)

        // Background split receives incremented `focus` -> must NOT steal focus or activate tray mode.
        send(bgSession, bgView, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(window.firstResponder === activeView.nativeEditorView, "background split must not steal first responder")
        XCTAssertFalse(bgView.agentUi.trayModeActive, "background split must not activate tray keyboard ring")

        // When current first responder refuses resignation, `focusNativeEditorIfEligible` returns false and tray mode stays off.
        let refusing = RefusingResponderView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        root.addSubview(refusing)
        window.makeFirstResponder(refusing)
        bgView.isActivePaneProvider = { true }
        XCTAssertFalse(bgView.focusNativeEditorIfEligible())
        send(bgSession, bgView, seq: 3, #"["set","tray",{"focus":3}]"#)
        XCTAssertTrue(window.firstResponder === refusing)
        XCTAssertFalse(bgView.agentUi.trayModeActive)
    }

    @MainActor
    func testTrayEnterIgnoresDisabledButtonAndUsesButtonNodeIdForEnabledButton() throws {
        let trayOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running","look":false},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"DisabledOnly"}}]},
            {"id":"c1.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
              {"id":"btn_disabled","k":"button","p":{"label":"Open","act":"tray.open=a1","disabled":true}}
            ]}
          ]},
          {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"running","look":false},"c":[
            {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"SecondEnabled"}}]},
            {"id":"c2.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
              {"id":"btn_skip","k":"button","p":{"label":"Skip","act":"tray.skip=a2","disabled":true}},
              {"id":"btn_ok","k":"button","p":{"label":"Retry","act":"tray.retry=a2"}}
            ]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (view, session) = makeView(trayOps, width: 640, height: 500)
        _ = makeMountedWindow(for: view, width: 640, height: 500)
        send(session, view, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)

        let enter = try makeKeyEvent(keyCode: 0x24, chars: "\r", ignoringMods: "\r")
        let right = try makeKeyEvent(keyCode: 0x7C, chars: "\u{F703}", ignoringMods: "\u{F703}")

        // Card 1 has only a disabled button -> Enter must emit nothing.
        events.removeAll()
        view.nativeEditorView.keyDown(with: enter)
        XCTAssertTrue(events.isEmpty, "Enter must not activate disabled button, got \(events)")

        // Card 2 has disabled first button and enabled second button -> Enter emits second button's action with button's nodeId.
        view.nativeEditorView.keyDown(with: right)
        events.removeAll()
        view.nativeEditorView.keyDown(with: enter)
        XCTAssertTrue(
            events.contains { $0.contains(#""id":"btn_ok""#) && $0.contains(#""act":"tray.retry""#) && $0.contains(#""value":"a2""#) },
            "expected btn_ok tray.retry=a2, got \(events)"
        )
    }

    @MainActor
    func testWorkTapeScrollPreservationClampNarrowSplitAndHugeTimestampSafety() throws {
        let lanesJson = (1...14).map { i in
            #"{"id":"l\#(i)","k":"row","p":{"role":"omp.tape.lane","ref":"a\#(i)","name":"Agent\#(i)","kind":"agent","status":"running","meta":"model"},"c":[{"id":"s\#(i)","k":"row","p":{"role":"omp.tape.span","t0":1000,"t1":\#(2000 + i * 500),"state":"ok","label":"step \#(i)"}}]}"#
        }.joined(separator: ",")
        let tapeOps = #"""
        ["add","ov","layer",null,{"id":"ov","k":"overlay","p":{"role":"omp.overlay.tape","size":"full","modal":true},"c":[
          {"id":"tape","k":"col","p":{"role":"omp.tape","start":1000,"now":15000,"follow":true},"c":[\#(lanesJson)]}
        ]}]
        """#
        let (view, session) = makeView(tapeOps, width: 700, height: 360)
        _ = makeMountedWindow(for: view, width: 700, height: 360)

        let tapeView = try XCTUnwrap(view.tapeViewCache["ov"])
        let scroll = tapeView.scrollView
        XCTAssertGreaterThan(tapeView.canvasView.frame.height, scroll.contentView.bounds.height, "14 lanes must overflow 360pt viewport")

        // Scroll down and verify periodic in-place refresh preserves scroll offset.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 120, accuracy: 1)

        send(session, view, seq: 2, #"["set","tape",{"now":20000}]"#)
        XCTAssertTrue(view.tapeViewCache["ov"] === tapeView)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 120, accuracy: 1, "in-place refresh must preserve scroll offset")

        // Shrink lanes to 1 -> scroll offset must clamp back to 0.
        let delOps = (2...14).map { #"["del","l\#($0)"]"# }.joined(separator: ",")
        send(session, view, seq: 3, delOps)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 1, "shrinking lanes must clamp scroll offset")

        // Narrow splits (220pt and 120pt) must keep playhead, spans, and header controls clean and unclipped.
        for narrowWidth in [CGFloat(220), CGFloat(120)] {
            view.frame = NSRect(x: 0, y: 0, width: narrowWidth, height: 360)
            view.updateLayerOverlayLayouts(forSize: view.bounds.size)
            view.layoutSubtreeIfNeeded()
            let audit = ViewLayoutAudit.audit(tapeView)
            XCTAssertTrue(audit.invalidFrames.isEmpty, "[\(narrowWidth)pt] invalid frames: \(audit.invalidFrames)")
            XCTAssertTrue(audit.horizontalOverflows.isEmpty, "[\(narrowWidth)pt] horizontal overflows: \(audit.horizontalOverflows)")
            let canvas = tapeView.canvasView
            XCTAssertLessThanOrEqual(canvas.playheadX, canvas.bounds.width, "playhead must stay inside \(narrowWidth)pt split")
            for lane in canvas.laneLayouts {
                for span in lane.spans {
                    XCTAssertLessThanOrEqual(span.rect.maxX, canvas.bounds.width + 0.5, "span must stay inside \(narrowWidth)pt split")
                }
            }
            // Exercise actual canvas drawing at narrow split width without crashing or overflowing.
            if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
                canvas.cacheDisplay(in: canvas.bounds, to: rep)
            }
        }

        // Huge finite timestamp (1e30) must not trap in formatDuration and must produce finite geometry.
        send(session, view, seq: 4, #"["set","tape",{"start":0,"now":1e30}]"#)
        XCTAssertFalse(tapeView.canvasView.playheadX.isNaN)
        XCTAssertTrue(tapeView.canvasView.playheadX.isFinite)
    }

    @MainActor
    func testTrayBatchDisabledSpaceNoOpStopTurnGatingAndDonePeekList() throws {
        // 1. When `batch` is absent/false, Space in tray mode is a no-op (no selection, no typed space).
        let noBatchOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running","actions":{"menu":[{"id":"tray.kill=a1","label":"Kill","danger":true}]}},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"NoStopAgent"}}]}
          ]},
          {"id":"pk","k":"col","p":{"role":"omp.tray.peek","ref":"done:rollup"},"c":[
            {"id":"pk.h","k":"row","p":{"role":"omp.tray.peek.head","status":"done"},"c":[
              {"id":"pk.n","k":"text","p":{"text":"Finished agents"}}
            ]},
            {"id":"pk.done","k":"col","p":{"role":"omp.tray.done"},"c":[
              {"id":"d1","k":"row","p":{"role":"omp.tray.done.item","status":"done","actions":{"click":"tray.open=done1"}},"c":[
                {"id":"d1.t","k":"text","p":{"text":"AuditPass — 12.4s"}}
              ]},
              {"id":"dmore","k":"text","p":{"role":"omp.tray.done.more","text":"+2 more completed"}}
            ]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (view, session) = makeView(noBatchOps, width: 640, height: 600)
        _ = makeMountedWindow(for: view, width: 640, height: 600)
        send(session, view, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)

        let space = try makeKeyEvent(keyCode: 0x31, chars: " ", ignoringMods: " ")
        view.nativeEditorView.keyDown(with: space)
        XCTAssertTrue(view.agentUi.traySelectedRefs.isEmpty, "Space must not select when batch is absent")
        XCTAssertEqual(view.nativeEditorView.string, "", "Space in tray mode must not type into composer")

        // 2. `omp.tray.done` peek items and `+N more` render, and clicking an item emits `tray.open=<id>`.
        XCTAssertNotNil(label("AuditPass — 12.4s", in: view))
        XCTAssertNotNil(label("+2 more completed", in: view))
        events.removeAll()
        try click("AuditPass — 12.4s", in: view)
        XCTAssertTrue(events.contains { $0.contains(#""act":"tray.open""#) && $0.contains(#""value":"done1""#) }, "got \(events)")

        // 3. When `batch: true` and only an agent without `tray.stop` is selected, Stop turn is disabled and emits nothing.
        send(session, view, seq: 3, #"["set","tray",{"batch":true}]"#)
        view.nativeEditorView.keyDown(with: space)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.agentUi.traySelectedRefs, ["a1"])
        let stopField = try XCTUnwrap(label("Stop turn", in: view))
        let stopBox = try XCTUnwrap(stopField.superview as? TspInteractiveBox)
        XCTAssertNil(stopBox.onClick, "Stop turn must be disabled when no selected agent has tray.stop")
        events.removeAll()
        let clickEv = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        stopBox.mouseDown(with: clickEv)
        XCTAssertTrue(events.isEmpty, "clicking disabled Stop turn must emit nothing, got \(events)")
    }

    @MainActor
    func testTrayModeExitsOnFocusLossAndStaticComposerReplacement() throws {
        let paneOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","batch":true,"focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[
            {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"Alpha"}}]}
          ]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (viewA, sessionA) = makeView(paneOps, width: 450, height: 600)
        let (viewB, _) = makeView(paneOps, width: 450, height: 600)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        viewA.frame = NSRect(x: 0, y: 0, width: 450, height: 600)
        viewB.frame = NSRect(x: 450, y: 0, width: 450, height: 600)
        root.addSubview(viewA)
        root.addSubview(viewB)
        window.contentView = root
        viewA.isActivePaneProvider = { true }
        viewB.isActivePaneProvider = { false }
        viewA.renderNow()
        viewB.renderNow()
        window.makeFirstResponder(viewA.nativeEditorView)

        // Enter tray mode in split A.
        send(sessionA, viewA, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(viewA.agentUi.trayModeActive)
        XCTAssertEqual(viewA.agentUi.trayModeHintLabel?.isHidden, false)

        // Switching first responder to split B exits tray mode in split A immediately.
        window.makeFirstResponder(viewB.nativeEditorView)
        XCTAssertFalse(viewA.agentUi.trayModeActive, "losing first responder to another split must exit tray mode")
        XCTAssertEqual(viewA.agentUi.trayModeHintLabel?.isHidden, true)

        // Returning focus to split A does NOT resume tray mode without another Alt+A.
        window.makeFirstResponder(viewA.nativeEditorView)
        XCTAssertFalse(viewA.agentUi.trayModeActive)

        // Re-enter tray mode, then mount a caret-anchored autocomplete popup -> tray mode must clear
        // and must NOT silently resume after the popup closes (Return forwards to composer, not tray peek).
        send(sessionA, viewA, seq: 3, #"["set","tray",{"focus":3}]"#)
        XCTAssertTrue(viewA.agentUi.trayModeActive)
        send(sessionA, viewA, seq: 4, #"""
        ["add","ac","layer",null,{"id":"ac","k":"overlay","p":{"anchor":{"caret":true}},"c":[
          {"id":"ac.list","k":"list","p":{"items":[{"id":"i1","label":"/help"}]}}
        ]}]
        """#)
        XCTAssertFalse(viewA.agentUi.trayModeActive, "caret-anchored popup must clear tray mode")
        // Even a focus increment while caret popup is open must not light the tray ring.
        send(sessionA, viewA, seq: 5, #"["set","tray",{"focus":4}]"#)
        XCTAssertFalse(viewA.agentUi.trayModeActive, "focus increment during caret popup must not activate tray mode")
        send(sessionA, viewA, seq: 6, #"["del","ac"]"#)
        XCTAssertFalse(viewA.agentUi.trayModeActive, "closing caret popup must not silently resume tray mode")
        var forwardedReturn = false
        viewA.onForwardKeyToTerminal = { ev in
            if ev.keyCode == 0x24 { forwardedReturn = true }
        }
        events.removeAll()
        let enterKey = try makeKeyEvent(keyCode: 0x24, chars: "\r", ignoringMods: "\r")
        viewA.nativeEditorView.keyDown(with: enterKey)
        XCTAssertTrue(forwardedReturn, "Return after caret popup dismissal must forward to composer")
        XCTAssertFalse(events.contains { $0.contains(#""act":"tray.peek""#) }, "Return must not trigger tray peek")

        // Re-enter tray mode, then switch composer to readonly/static face -> tray mode must clear.
        send(sessionA, viewA, seq: 7, #"["set","tray",{"focus":5}]"#)
        XCTAssertTrue(viewA.agentUi.trayModeActive)
        send(sessionA, viewA, seq: 8, #"["set","input",{"readonly":true}]"#)
        XCTAssertFalse(viewA.agentUi.trayModeActive, "static composer replacement must exit tray mode")
    }

    @MainActor
    func testTrayLiveRemovalAndReorderRevealsDisplacedFocusedCard() throws {
        let trayOps = #"""
        ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","focus":1},"c":[
          {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[{"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"Card1"}}]}]},
          {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"running"},"c":[{"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"Card2"}}]}]},
          {"id":"c3","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a3","status":"running"},"c":[{"id":"c3.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c3.n","k":"text","p":{"role":"omp.tray.name","text":"Card3"}}]}]},
          {"id":"c4","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a4","status":"running"},"c":[{"id":"c4.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c4.n","k":"text","p":{"role":"omp.tray.name","text":"Card4"}}]}]}
        ]}],
        ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
          {"id":"input","k":"editor","p":{"text":"","cursor":0}}
        ]}],
        ["focus","input"]
        """#
        let (view, session) = makeView(trayOps, width: 320, height: 500)
        _ = makeMountedWindow(for: view, width: 320, height: 500)
        send(session, view, seq: 2, #"["set","tray",{"focus":2}]"#)
        XCTAssertTrue(view.agentUi.trayModeActive)

        let right = try makeKeyEvent(keyCode: 0x7C, chars: "\u{F703}", ignoringMods: "\u{F703}")
        view.nativeEditorView.keyDown(with: right) // a2
        view.nativeEditorView.keyDown(with: right) // a3
        view.nativeEditorView.keyDown(with: right) // a4 (far right)
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a4")
        let scrollBeforeDel = try XCTUnwrap(view.agentUi.trayStripScrollView)
        XCTAssertGreaterThan(scrollBeforeDel.contentView.bounds.origin.x, 100)

        // 1. Removing focused card `c4` falls back to `a1` and reveals `a1` back into view.
        send(session, view, seq: 3, #"["del","c4"]"#)
        XCTAssertEqual(view.agentUi.trayFocusedRef, "a1")
        let scrollAfterDel = try XCTUnwrap(view.agentUi.trayStripScrollView)
        let card1 = try XCTUnwrap(view.agentUi.trayCardViewsByRef["a1"])
        let docAfterDel = try XCTUnwrap(scrollAfterDel.documentView)
        let card1Frame = card1.convert(card1.bounds, to: docAfterDel)
        XCTAssertTrue(
            scrollAfterDel.contentView.bounds.intersects(card1Frame) && card1Frame.minX >= scrollAfterDel.contentView.bounds.minX - 1,
            "fallback focused card a1 must be revealed into view (card=\(card1Frame), visible=\(scrollAfterDel.contentView.bounds))"
        )

        // 2. Reordering focused card `c1` to the far end reveals `a1` into view on the right.
        send(session, view, seq: 4, #"["move","c1","tray",null]"#)
        let scrollAfterMove = try XCTUnwrap(view.agentUi.trayStripScrollView)
        let movedCard1 = try XCTUnwrap(view.agentUi.trayCardViewsByRef["a1"])
        let docAfterMove = try XCTUnwrap(scrollAfterMove.documentView)
        let movedFrame = movedCard1.convert(movedCard1.bounds, to: docAfterMove)
        XCTAssertTrue(
            movedFrame.maxX <= scrollAfterMove.contentView.bounds.maxX + 1 && movedFrame.minX >= scrollAfterMove.contentView.bounds.minX - 1,
            "reordered focused card a1 must be revealed into view (card=\(movedFrame), visible=\(scrollAfterMove.contentView.bounds))"
        )
    }

    @MainActor
    func testFleetReceiptFiltersDurationAndCostAndDispatchesActions() throws {
        XCTAssertEqual(TspSurfaceView.filteredFleetReceiptMeta("3m46s · $0.441"), "")
        XCTAssertEqual(TspSurfaceView.filteredFleetReceiptMeta("31.0s · $0.168"), "")
        XCTAssertEqual(TspSurfaceView.filteredFleetReceiptMeta("420ms · <$0.01"), "")
        XCTAssertEqual(TspSurfaceView.filteredFleetReceiptMeta("+12 −3 · 31.0s · exit 1 · $0.168"), "+12 −3 · exit 1")

        let ops = #"""
        ["add","r1","main",null,{"id":"r1","k":"col","p":{"role":"omp.fleet.receipt","propRef":"a1","status":"done","gap":"xs"},"c":[
          {"id":"r1.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
            {"id":"r1.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"✓"}},
            {"id":"r1.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"cterm-voice-check"}},
            {"id":"r1.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"finished"}},
            {"id":"r1.m","k":"text","p":{"role":"omp.fleet.receipt.meta","spans":[{"s":"dim","t":"31.0s · $0.168"}]}}
          ]},
          {"id":"r1.l","k":"text","p":{"role":"omp.fleet.receipt.line","text":"This is functionality of the native cTerm.app."}},
          {"id":"r1.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
            {"id":"r1.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.open=a1"}}}
          ]}
        ]}],
        ["add","r2","main",null,{"id":"r2","k":"col","p":{"role":"omp.fleet.receipt","propRef":"a1","status":"stopped","gap":"xs"},"c":[
          {"id":"r2.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
            {"id":"r2.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"▪"}},
            {"id":"r2.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"cterm-voice-check"}},
            {"id":"r2.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"stopped"}}
          ]},
          {"id":"r2.l","k":"text","p":{"role":"omp.fleet.receipt.line","text":"The recognizer configuration was interrupted."}},
          {"id":"r2.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
            {"id":"r2.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.open=a1"}}}
          ]}
        ]}]
        """#
        events = []
        let (view, _) = makeView(ops, width: 640, height: 320)

        XCTAssertNotNil(label("cterm-voice-check", in: view.mainScrollView))
        XCTAssertNotNil(label("finished", in: view.mainScrollView))
        XCTAssertNotNil(label("stopped", in: view.mainScrollView))
        XCTAssertNil(label("31.0s", in: view.mainScrollView), "duration must be stripped from fleet receipt")
        XCTAssertNil(label("$0.168", in: view.mainScrollView), "cost must be stripped from fleet receipt")

        // Verify distinct verb colors between done ("finished") and stopped ("stopped").
        let finishedLbl = try XCTUnwrap(label("finished", in: view.mainScrollView))
        let stoppedLbl = try XCTUnwrap(label("stopped", in: view.mainScrollView))
        let finishedColor = finishedLbl.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let stoppedColor = stoppedLbl.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertNotEqual(finishedColor, stoppedColor, "stopped receipt must be visually distinct from done")

        // Verify Show button is wired to its click action.
        func findView(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews {
                if let hit = findView(id, in: sub) { return hit }
            }
            return nil
        }
        let showBtn = try XCTUnwrap(findView("tsp:r1.show", in: view.mainScrollView) as? TspInteractiveBox)
        let dummy = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        showBtn.onClick?(dummy)
        XCTAssertTrue(
            events.contains { $0.contains(#""act":"tray.open""#) && $0.contains(#""value":"a1""#) },
            "Show button must dispatch tray.open action with ref value"
        )
    }
}
