import AppKit
import XCTest

final class PaneTreeTests: XCTestCase {
    @MainActor
    func testRootSplitsInstallNativeOrientationAndVisualOrder() {
        let sideFirst = NSView()
        let sideSecond = NSView()
        let sideTree = PaneTree(root: sideFirst)
        XCTAssertEqual(sideTree.split(sideFirst, with: sideSecond, axis: .sideBySide), .updated)
        let sideController = try! XCTUnwrap(sideTree.rootViewController as? NSSplitViewController)
        XCTAssertTrue(sideController.splitView.isVertical)
        XCTAssertTrue(sideTree.leaves[0] === sideFirst)
        XCTAssertTrue(sideTree.leaves[1] === sideSecond)

        let stackedFirst = NSView()
        let stackedSecond = NSView()
        let stackedTree = PaneTree(root: stackedFirst)
        XCTAssertEqual(stackedTree.split(stackedFirst, with: stackedSecond, axis: .stacked), .updated)
        let stackedController = try! XCTUnwrap(stackedTree.rootViewController as? NSSplitViewController)
        XCTAssertFalse(stackedController.splitView.isVertical)
        XCTAssertTrue(stackedTree.leaves[0] === stackedFirst)
        XCTAssertTrue(stackedTree.leaves[1] === stackedSecond)
    }

    @MainActor
    func testMixedNestedSplitPreservesRootAndLeafOrder() {
        let first = NSView()
        let right = NSView()
        let belowFirst = NSView()
        let tree = PaneTree(root: first)
        _ = tree.split(first, with: right, axis: .sideBySide)
        let originalRoot = tree.rootViewController
        let root = try! XCTUnwrap(tree.root as? PaneTree<NSView>.BranchNode)
        root.viewController.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        root.viewController.view.layoutSubtreeIfNeeded()
        root.splitController.splitView.setPosition(280, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        let dividerBeforeNestedSplit = root.dividerPosition

        XCTAssertEqual(tree.split(first, with: belowFirst, axis: .stacked), .updated)
        drainMainQueue()
        XCTAssertTrue(tree.rootViewController === originalRoot)
        XCTAssertEqual(tree.leaves.count, 3)
        XCTAssertTrue(tree.leaves[0] === first)
        XCTAssertTrue(tree.leaves[1] === belowFirst)
        XCTAssertTrue(tree.leaves[2] === right)

        XCTAssertEqual(root.dividerPosition, dividerBeforeNestedSplit, accuracy: 1)
        let nested = try! XCTUnwrap(root.first as? PaneTree<NSView>.BranchNode)
        XCTAssertFalse(nested.splitController.splitView.isVertical)
        XCTAssertTrue(root.splitController.splitViewItems[0].viewController === nested.viewController)
        let firstController = try! XCTUnwrap(nested.splitController.splitViewItems.first?.viewController)
        XCTAssertTrue(firstController.parent === nested.splitController)
        XCTAssertTrue(firstController.view.isDescendant(of: nested.splitController.splitView))
        root.splitController.splitView.setPosition(340, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        let dividerBeforeNestedRemoval = root.dividerPosition
        if case .surviving(let survivor) = tree.remove(belowFirst) {
            drainMainQueue()
            XCTAssertTrue(survivor === first)
        } else {
            XCTFail("nested removal should preserve the root")
        }
        root.viewController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(root.dividerPosition, dividerBeforeNestedRemoval, accuracy: 1)
    }

    @MainActor
    func testRemovalCollapsesParentAndEmptiesSoleRoot() {
        let first = NSView()
        let right = NSView()
        let nested = NSView()
        let tree = PaneTree(root: first)
        _ = tree.split(first, with: right, axis: .sideBySide)
        _ = tree.split(first, with: nested, axis: .stacked)

        switch tree.remove(nested) {
        case .surviving(let survivor):
            XCTAssertTrue(survivor === first)
        default:
            XCTFail("nested removal should preserve the root")
        }
        XCTAssertEqual(tree.leaves.count, 2)
        XCTAssertTrue(tree.leaves[0] === first)
        XCTAssertTrue(tree.leaves[1] === right)
        let rootAfterNestedRemoval = try! XCTUnwrap(tree.root as? PaneTree<NSView>.BranchNode)
        XCTAssertTrue(rootAfterNestedRemoval.splitController.splitViewItems[0].viewController.parent
            === rootAfterNestedRemoval.splitController)

        switch tree.remove(right) {
        case .surviving(let survivor):
            XCTAssertTrue(survivor === first)
        default:
            XCTFail("root branch removal should replace the root")
        }
        XCTAssertNil(tree.rootViewController?.parent)
        XCTAssertNil(first.superview?.superview)

        if case .emptied = tree.remove(first) {
            XCTAssertNil(tree.root)
            XCTAssertNil(tree.rootViewController)
        } else {
            XCTFail("sole leaf removal should empty the tree")
        }
    }

    @MainActor
    func testDirectionalNeighborsAcrossMixedNestedSplits() {
        let bottomLeft = NSView()
        let topLeft = NSView()
        let bottomRight = NSView()
        let topRight = NSView()
        let tree = PaneTree(root: bottomLeft)
        _ = tree.split(bottomLeft, with: bottomRight, axis: .sideBySide)
        _ = tree.split(bottomLeft, with: topLeft, axis: .stacked)
        _ = tree.split(bottomRight, with: topRight, axis: .stacked)

        let rects: [ObjectIdentifier: CGRect] = [
            ObjectIdentifier(bottomLeft): CGRect(x: 0, y: 0, width: 100, height: 100),
            ObjectIdentifier(topLeft): CGRect(x: 0, y: 100, width: 100, height: 100),
            ObjectIdentifier(bottomRight): CGRect(x: 100, y: 0, width: 100, height: 100),
            ObjectIdentifier(topRight): CGRect(x: 100, y: 100, width: 100, height: 100),
        ]

        XCTAssertTrue(tree.neighbor(of: bottomLeft, direction: .right, rects: rects) === bottomRight)
        XCTAssertTrue(tree.neighbor(of: bottomRight, direction: .left, rects: rects) === bottomLeft)
        XCTAssertTrue(tree.neighbor(of: bottomLeft, direction: .up, rects: rects) === topLeft)
        XCTAssertTrue(tree.neighbor(of: topLeft, direction: .down, rects: rects) === bottomLeft)
        XCTAssertNil(tree.neighbor(of: topLeft, direction: .up, rects: rects))
        XCTAssertNil(tree.neighbor(of: topRight, direction: .right, rects: rects))
    }

    func testPhysicalModifierStateDistinguishesOverlappingSides() {
        let pairs: [(UInt16, UInt, UInt16, UInt)] = [
            (0x38, UInt(NX_DEVICELSHIFTKEYMASK), 0x3C, UInt(NX_DEVICERSHIFTKEYMASK)),
            (0x3B, UInt(NX_DEVICELCTLKEYMASK), 0x3E, UInt(NX_DEVICERCTLKEYMASK)),
            (0x3A, UInt(NX_DEVICELALTKEYMASK), 0x3D, UInt(NX_DEVICERALTKEYMASK)),
            (0x37, UInt(NX_DEVICELCMDKEYMASK), 0x36, UInt(NX_DEVICERCMDKEYMASK)),
        ]
        for (leftKey, leftMask, rightKey, rightMask) in pairs {
            let both = NSEvent.ModifierFlags(rawValue: leftMask | rightMask)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: leftKey, flags: both), true)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: rightKey, flags: both), true)

            let leftOnly = NSEvent.ModifierFlags(rawValue: leftMask)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: leftKey, flags: leftOnly), true)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: rightKey, flags: leftOnly), false)

            let rightOnly = NSEvent.ModifierFlags(rawValue: rightMask)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: leftKey, flags: rightOnly), false)
            XCTAssertEqual(ModifierKeyState.isPressed(keyCode: rightKey, flags: rightOnly), true)
        }
    }

    @MainActor
    func testZoomCollapseRestoreAndInactiveDimming() {
        let left = NSView()
        let upperRight = NSView()
        let lowerRight = NSView()
        let tree = PaneTree(root: left)
        _ = tree.split(left, with: upperRight, axis: .sideBySide)
        _ = tree.split(upperRight, with: lowerRight, axis: .stacked)

        let root = try! XCTUnwrap(tree.root as? PaneTree<NSView>.BranchNode)
        let nested = try! XCTUnwrap(root.second as? PaneTree<NSView>.BranchNode)
        XCTAssertTrue(root.splitController.splitViewItems.allSatisfy { !$0.canCollapse })
        XCTAssertTrue(nested.splitController.splitViewItems.allSatisfy { !$0.canCollapse })

        root.viewController.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        root.viewController.view.layoutSubtreeIfNeeded()
        let initialRootDivider = root.dividerPosition
        let initialNestedDivider = nested.dividerPosition
        root.splitController.splitView.setPosition(280, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        nested.splitController.splitView.setPosition(175, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        let rootDivider = root.dividerPosition
        let nestedDivider = nested.dividerPosition
        XCTAssertGreaterThan(abs(rootDivider - initialRootDivider), 1)
        XCTAssertGreaterThan(abs(nestedDivider - initialNestedDivider), 1)

        let hidden = tree.setZoomed(lowerRight)
        XCTAssertEqual(hidden.count, 2)
        XCTAssertTrue(hidden.contains { $0 === left })
        XCTAssertTrue(hidden.contains { $0 === upperRight })
        XCTAssertTrue(tree.zoomedLeaf === lowerRight)
        XCTAssertTrue(root.splitController.splitViewItems[0].isCollapsed)
        XCTAssertFalse(root.splitController.splitViewItems[1].isCollapsed)
        XCTAssertTrue(nested.splitController.splitViewItems[0].isCollapsed)
        XCTAssertFalse(nested.splitController.splitViewItems[1].isCollapsed)
        root.viewController.view.layoutSubtreeIfNeeded()
        let rootHiddenView = root.splitController.splitView.arrangedSubviews[0]
        let rootVisibleView = root.splitController.splitView.arrangedSubviews[1]
        let nestedHiddenView = nested.splitController.splitView.arrangedSubviews[0]
        let nestedVisibleView = nested.splitController.splitView.arrangedSubviews[1]
        XCTAssertTrue(root.splitController.splitView.isSubviewCollapsed(rootHiddenView))
        XCTAssertTrue(nested.splitController.splitView.isSubviewCollapsed(nestedHiddenView))
        XCTAssertEqual(
            rootVisibleView.frame.width,
            root.splitController.splitView.bounds.width,
            accuracy: 1
        )
        XCTAssertEqual(
            nestedVisibleView.frame.height,
            nested.splitController.splitView.bounds.height,
            accuracy: 1
        )

        tree.updateDimming(activeLeaf: lowerRight, enabled: true)
        XCTAssertFalse(tree.isDimmed(left))
        XCTAssertFalse(tree.isDimmed(upperRight))
        XCTAssertFalse(tree.isDimmed(lowerRight))
        XCTAssertFalse(tree.isMaximizedBadgeVisible(left))
        XCTAssertFalse(tree.isMaximizedBadgeVisible(upperRight))
        XCTAssertTrue(tree.isMaximizedBadgeVisible(lowerRight))
        root.viewController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(lowerRight.frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(lowerRight.frame.minY, 0, accuracy: 0.5)

        tree.setZoomed(nil)
        XCTAssertNil(tree.zoomedLeaf)
        XCTAssertFalse(tree.isMaximizedBadgeVisible(lowerRight))
        XCTAssertFalse(root.splitController.splitViewItems[0].isCollapsed)
        XCTAssertFalse(nested.splitController.splitViewItems[0].isCollapsed)
        root.viewController.view.layoutSubtreeIfNeeded()
        drainMainQueue()
        root.viewController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(lowerRight.frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(lowerRight.frame.minY, 0, accuracy: 0.5)
        XCTAssertEqual(root.dividerPosition, rootDivider, accuracy: 1)
        XCTAssertEqual(nested.dividerPosition, nestedDivider, accuracy: 1)

        tree.updateDimming(activeLeaf: lowerRight, enabled: true)
        XCTAssertTrue(tree.isDimmed(left))
        XCTAssertTrue(tree.isDimmed(upperRight))
        XCTAssertFalse(tree.isDimmed(lowerRight))
    }

    @MainActor
    func testTabWidthCapsAt200AndShrinksWhenOverflowing() {
        XCTAssertEqual(TabBarView.tabWidth(count: 1, availableWidth: 800), 200)
        XCTAssertEqual(TabBarView.tabWidth(count: 3, availableWidth: 900), 200)
        XCTAssertEqual(TabBarView.tabWidth(count: 6, availableWidth: 900), 150)
        XCTAssertEqual(TabBarView.tabWidth(count: 0, availableWidth: 900), 0)
    }

    @MainActor
    func testSplitDoesNotAutoRebalanceAndEqualizeAllPanesBalancesEveryDirection() {
        let a = NSView()
        let b = NSView()
        let c = NSView()
        let d = NSView()
        let b2 = NSView()
        let b3 = NSView()
        let tree = PaneTree(root: a)
        _ = tree.split(a, with: b, axis: .sideBySide)
        let rootView = try! XCTUnwrap(tree.rootViewController?.view)
        rootView.frame = NSRect(x: 0, y: 0, width: 902, height: 602)
        rootView.layoutSubtreeIfNeeded()
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()

        _ = tree.split(b, with: c, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 450.5, accuracy: 1.5)
        XCTAssertEqual(b.frame.width, 224.75, accuracy: 1.5)
        XCTAssertEqual(c.frame.width, 224.75, accuracy: 1.5)

        tree.equalizeAllPanes()
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 300, accuracy: 1)
        XCTAssertEqual(b.frame.width, 300, accuracy: 1)
        XCTAssertEqual(c.frame.width, 300, accuracy: 1)

        _ = tree.split(a, with: d, axis: .sideBySide)
        _ = tree.split(b, with: b2, axis: .stacked)
        _ = tree.split(b2, with: b3, axis: .stacked)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()

        tree.equalizeAllPanes()
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, d, b, c] {
            XCTAssertEqual(leaf.frame.width, 224.75, accuracy: 1.5)
        }
        for leaf in [b, b2, b3] {
            XCTAssertEqual(leaf.frame.height, 200, accuracy: 1)
        }
    }

    @MainActor
    func testDividerCannotShrinkPaneBelowMinimumThickness() {
        let a = NSView()
        let b = NSView()
        let c = NSView()
        let tree = PaneTree(root: a)
        _ = tree.split(a, with: b, axis: .sideBySide)
        _ = tree.split(b, with: c, axis: .sideBySide)
        let root = try! XCTUnwrap(tree.root as? PaneTree<NSView>.BranchNode)
        root.viewController.view.frame = NSRect(x: 0, y: 0, width: 902, height: 600)
        root.viewController.view.layoutSubtreeIfNeeded()
        drainMainQueue()
        root.viewController.view.layoutSubtreeIfNeeded()

        root.splitController.splitView.setPosition(1, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(a.frame.width, PaneTree<NSView>.minPaneThickness - 0.5)

        root.splitController.splitView.setPosition(900, ofDividerAt: 0)
        root.viewController.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(b.frame.width, PaneTree<NSView>.minPaneThickness - 0.5)
        XCTAssertGreaterThanOrEqual(c.frame.width, PaneTree<NSView>.minPaneThickness - 0.5)
    }

    @MainActor
    func testSearchBarOverlayFormattingMaximizedOffsetAndCopyPaste() {
        let left = NSView()
        let right = NSView()
        let tree = PaneTree(root: left)
        _ = tree.split(left, with: right, axis: .sideBySide)
        let rootView = try! XCTUnwrap(tree.rootViewController?.view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = rootView
        rootView.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        rootView.layoutSubtreeIfNeeded()

        let bar = try! XCTUnwrap(tree.searchBar(for: right))
        XCTAssertTrue(bar.isHidden)
        XCTAssertFalse(tree.isSearchVisible(for: right))

        bar.isHidden = false
        bar.setQuery("needle")
        XCTAssertTrue(tree.isSearchVisible(for: right))
        XCTAssertEqual(bar.countText, "")
        bar.setTotal(14)
        XCTAssertEqual(bar.countText, "-/14")
        bar.setSelected(2)
        XCTAssertEqual(bar.countText, "3/14")
        bar.setTotal(0)
        XCTAssertEqual(bar.countText, "0/0")
        bar.setQuery("")
        XCTAssertEqual(bar.countText, "")

        rootView.layoutSubtreeIfNeeded()
        let container = try! XCTUnwrap(right.superview)
        XCTAssertEqual(container.bounds.maxX - bar.frame.maxX, 8, accuracy: 1)

        tree.setZoomed(right)
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.bounds.maxX - bar.frame.maxX, 36, accuracy: 1)

        tree.setZoomed(nil)
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.bounds.maxX - bar.frame.maxX, 8, accuracy: 1)

        // Verify Copy and Paste work directly via the search field's field editor.
        let savedClipboard = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let savedClipboard {
                NSPasteboard.general.setString(savedClipboard, forType: .string)
            }
        }
        var observedQuery = ""
        bar.onQueryChanged = { observedQuery = $0 }
        bar.setQuery("hello-search")
        bar.focusField(selectAll: true)
        XCTAssertTrue(bar.containsFirstResponder(in: window))
        let editor = try! XCTUnwrap(bar.textField.currentEditor() as? NSTextView)
        editor.copy(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "hello-search")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("pasted-query", forType: .string)
        editor.selectAll(nil)
        editor.paste(nil)
        XCTAssertEqual(bar.query, "pasted-query")
        XCTAssertEqual(observedQuery, "pasted-query")
    }

    @MainActor
    func testScrollbarProgressBarAndShellEscape() {
        XCTAssertEqual(ShellEscape.escape("/Users/test/file.txt"), "/Users/test/file.txt")
        XCTAssertEqual(ShellEscape.escape("/tmp/my file (1).txt"), "/tmp/my\\ file\\ \\(1\\).txt")
        XCTAssertEqual(ShellEscape.escape("a'b\"$c"), "a\\'b\\\"\\$c")
        XCTAssertEqual(ShellEscape.escape(""), "''")

        let nonScrollable = PaneScrollerView.metrics(total: 40, offset: 0, len: 40)
        XCTAssertFalse(nonScrollable.visible)
        let top = PaneScrollerView.metrics(total: 200, offset: 0, len: 50)
        XCTAssertTrue(top.visible)
        XCTAssertEqual(top.proportion, 0.25, accuracy: 0.001)
        XCTAssertEqual(top.value, 0.0, accuracy: 0.001)
        let bottom = PaneScrollerView.metrics(total: 200, offset: 150, len: 50)
        XCTAssertEqual(bottom.value, 1.0, accuracy: 0.001)

        let leaf = NSView()
        let tree = PaneTree(root: leaf)
        let rootView = try! XCTUnwrap(tree.rootViewController?.view)
        rootView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        rootView.layoutSubtreeIfNeeded()

        let progress = try! XCTUnwrap(tree.progressBar(for: leaf))
        XCTAssertTrue(progress.isHidden)
        tree.setProgress(.set(50), for: leaf)
        rootView.layoutSubtreeIfNeeded()
        XCTAssertFalse(progress.isHidden)
        XCTAssertEqual(progress.fillWidth, 200, accuracy: 1)
        tree.setProgress(.error(nil), for: leaf)
        XCTAssertEqual(progress.fillWidth, 400, accuracy: 1)
        tree.setProgress(.hidden, for: leaf)
        XCTAssertTrue(progress.isHidden)

        let scroller = try! XCTUnwrap(tree.scroller(for: leaf))
        XCTAssertTrue(scroller.isHidden)
        scroller.update(total: 200, offset: 75, len: 50)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertEqual(scroller.doubleValue, 0.5, accuracy: 0.001)
        scroller.update(total: 50, offset: 0, len: 50)
        XCTAssertTrue(scroller.isHidden)
    }
    @MainActor
    func testMuxManifestRoundTripsNestedPaneOrderAndAxes() {
        let first = MuxPaneID()
        let second = MuxPaneID()
        let third = MuxPaneID()
        let manifest: MuxPaneNode = .split(
            axis: .sideBySide,
            firstFraction: 0.4,
            first: .pane(first),
            second: .split(
                axis: .stacked,
                firstFraction: 0.65,
                first: .pane(second),
                second: .pane(third)
            )
        )
        var ids: [ObjectIdentifier: MuxPaneID] = [:]
        let tree = PaneTree<NSView>(muxNode: manifest) { id in
            let view = NSView(frame: .zero)
            ids[ObjectIdentifier(view)] = id
            return view
        }
        let exported = tree.muxNode { ids[ObjectIdentifier($0)]! }
        XCTAssertEqual(exported?.paneIDs, [first, second, third])
        guard case .split(.sideBySide, _, .pane(first), .split(.stacked, _, .pane(second), .pane(third))) = exported else {
            return XCTFail("unexpected exported split topology")
        }
    }

    @MainActor
    private func drainMainQueue() {
        let queueDrained = XCTestExpectation(description: "main queue drained")
        DispatchQueue.main.async { queueDrained.fulfill() }
        XCTAssertEqual(XCTWaiter.wait(for: [queueDrained], timeout: 1), .completed)
    }

}
