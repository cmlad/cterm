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
    func testSplitEqualizesWhenEvenAndPreservesWhenUneven() {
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

        // 2 (even) -> 3 (even)
        _ = tree.split(b, with: c, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 300, accuracy: 1.5)
        XCTAssertEqual(b.frame.width, 300, accuracy: 1.5)
        XCTAssertEqual(c.frame.width, 300, accuracy: 1.5)

        // 3 (even) -> 4 (even)
        _ = tree.split(a, with: d, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, d, b, c] {
            XCTAssertEqual(leaf.frame.width, 224.75, accuracy: 1.5)
        }

        // Stacked splits inside b: 2 (even) -> 3 (even) without touching horizontal splits.
        _ = tree.split(b, with: b2, axis: .stacked)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        _ = tree.split(b2, with: b3, axis: .stacked)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [b, b2, b3] {
            XCTAssertEqual(leaf.frame.height, 200, accuracy: 1.5)
        }
        for leaf in [a, d, b, c] {
            XCTAssertEqual(leaf.frame.width, 224.75, accuracy: 1.5)
        }
    }

    @MainActor
    func testUnevenSplitDoesNotAutoEqualizeAndEqualizeAllPanesRestoresBalance() {
        let a = NSView()
        let b = NSView()
        let c = NSView()
        let d = NSView()
        let e = NSView()
        let b2 = NSView()
        let b3 = NSView()
        let tree = PaneTree(root: a)
        _ = tree.split(a, with: b, axis: .sideBySide)
        let rootBranch = try! XCTUnwrap(tree.root as? PaneTree<NSView>.BranchNode)
        let rootView = rootBranch.viewController.view
        rootView.frame = NSRect(x: 0, y: 0, width: 1600, height: 602)
        rootView.layoutSubtreeIfNeeded()
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()

        // Make the 2-pane split uneven.
        rootBranch.splitController.splitView.setPosition(700, ofDividerAt: 0)
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 700, accuracy: 1.5)

        // 2 (uneven) -> 3 (stays uneven: a stays 700, b|c splits the remainder in half)
        _ = tree.split(b, with: c, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 700, accuracy: 1.5)
        XCTAssertEqual(b.frame.width, 449, accuracy: 1.5)
        XCTAssertEqual(c.frame.width, 449, accuracy: 1.5)

        // 3 (uneven) -> 4 (still stays uneven)
        _ = tree.split(c, with: d, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 700, accuracy: 1.5)
        XCTAssertEqual(b.frame.width, 449, accuracy: 1.5)
        XCTAssertEqual(c.frame.width, 224, accuracy: 1.5)
        XCTAssertEqual(d.frame.width, 224, accuracy: 1.5)

        // Orthogonal stacked split inside b still auto-equalizes its own axis without disturbing horizontal widths.
        _ = tree.split(b, with: b2, axis: .stacked)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        _ = tree.split(b2, with: b3, axis: .stacked)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(a.frame.width, 700, accuracy: 1.5)
        for leaf in [b, b2, b3] {
            XCTAssertEqual(leaf.frame.height, 200, accuracy: 1.5)
        }

        // Manual equalizeAllPanes balances every direction, and subsequent splits auto-equalize again.
        tree.equalizeAllPanes()
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, b, c, d] {
            XCTAssertEqual(leaf.frame.width, 399.25, accuracy: 1.5)
        }
        for leaf in [b, b2, b3] {
            XCTAssertEqual(leaf.frame.height, 200, accuracy: 1.5)
        }

        _ = tree.split(d, with: e, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, b, c, d, e] {
            XCTAssertEqual(leaf.frame.width, 319.2, accuracy: 1.5)
        }
    }

    @MainActor
    func testRemoveEqualizesWhenEvenAndPreservesWhenUneven() {
        // 4 (even) -> close 1 -> 3 (even) -> close root-side leaf -> 2 (even)
        let a = NSView()
        let b = NSView()
        let c = NSView()
        let d = NSView()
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
        _ = tree.split(c, with: d, axis: .sideBySide)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, b, c, d] {
            XCTAssertEqual(leaf.frame.width, 224.75, accuracy: 1.5)
        }

        // 4 (even) -> 3 (even)
        _ = tree.remove(d)
        drainMainQueue()
        rootView.layoutSubtreeIfNeeded()
        for leaf in [a, b, c] {
            XCTAssertEqual(leaf.frame.width, 300, accuracy: 1.5)
        }

        // 3 (even) -> 2 (even), closing the root-level leaf `a`
        _ = tree.remove(a)
        let newRootView = try! XCTUnwrap(tree.rootViewController?.view)
        newRootView.frame = NSRect(x: 0, y: 0, width: 902, height: 602)
        newRootView.layoutSubtreeIfNeeded()
        drainMainQueue()
        newRootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(b.frame.width, 450.5, accuracy: 1.5)
        XCTAssertEqual(c.frame.width, 450.5, accuracy: 1.5)

        // Uneven 4 -> close 1 -> stays uneven (does not equalize)
        let u1 = NSView()
        let u2 = NSView()
        let u3 = NSView()
        let u4 = NSView()
        let unevenTree = PaneTree(root: u1)
        _ = unevenTree.split(u1, with: u2, axis: .sideBySide)
        let unevenRoot = try! XCTUnwrap(unevenTree.root as? PaneTree<NSView>.BranchNode)
        let unevenView = unevenRoot.viewController.view
        unevenView.frame = NSRect(x: 0, y: 0, width: 1600, height: 602)
        unevenView.layoutSubtreeIfNeeded()
        drainMainQueue()
        unevenView.layoutSubtreeIfNeeded()

        unevenRoot.splitController.splitView.setPosition(700, ofDividerAt: 0)
        unevenView.layoutSubtreeIfNeeded()
        _ = unevenTree.split(u2, with: u3, axis: .sideBySide)
        drainMainQueue()
        unevenView.layoutSubtreeIfNeeded()
        _ = unevenTree.split(u3, with: u4, axis: .sideBySide)
        drainMainQueue()
        unevenView.layoutSubtreeIfNeeded()

        _ = unevenTree.remove(u4)
        drainMainQueue()
        unevenView.layoutSubtreeIfNeeded()
        XCTAssertEqual(u1.frame.width, 700, accuracy: 1.5)
        XCTAssertEqual(u2.frame.width, 449, accuracy: 1.5)
        XCTAssertEqual(u3.frame.width, 449, accuracy: 1.5)

        _ = unevenTree.remove(u3)
        drainMainQueue()
        unevenView.layoutSubtreeIfNeeded()
        XCTAssertEqual(u1.frame.width, 700, accuracy: 1.5)
        XCTAssertEqual(u2.frame.width, 899, accuracy: 1.5)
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
    func testMuxManifestRoundTripsNestedPaneOrderAndAxes() throws {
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
        guard case .split(.sideBySide, let outer, .pane(first), .split(.stacked, let inner, .pane(second), .pane(third))) = exported else {
            return XCTFail("unexpected exported split topology")
        }
        // Before the tree has a size, export must hand back the saved ratios, not the unlaid-out ones.
        XCTAssertEqual(outer, 0.4, accuracy: 1e-9)
        XCTAssertEqual(inner, 0.65, accuracy: 1e-9)

        let root = try XCTUnwrap(tree.rootViewController)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        root.view.frame = host.bounds
        host.addSubview(root.view)
        root.view.layoutSubtreeIfNeeded()
        tree.applyPendingFractions()

        let outerSplit = tree.splitViews[0]
        let innerSplit = tree.splitViews[1]
        XCTAssertEqual(outerSplit.arrangedSubviews[0].frame.width / outerSplit.bounds.width, 0.4, accuracy: 0.01)
        XCTAssertEqual(innerSplit.arrangedSubviews[0].frame.height / innerSplit.bounds.height, 0.65, accuracy: 0.01)
        guard case .split(_, let laidOuter, _, .split(_, let laidInner, _, _)) = tree.muxNode(paneID: { ids[ObjectIdentifier($0)]! }) else {
            return XCTFail("unexpected exported split topology after layout")
        }
        XCTAssertEqual(laidOuter, 0.4, accuracy: 0.01)
        XCTAssertEqual(laidInner, 0.65, accuracy: 0.01)
    }

    @MainActor
    func testPaneFocusMenuSupportsCmdOptionAndCmdControlArrows() throws {
        _ = NSApplication.shared
        final class Target: NSObject {
            var calls = 0
            @objc func focusLeft(_ sender: Any?) { calls += 1 }
        }
        let target = Target()
        let menu = NSMenu(title: "Pane")
        let eq = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let optItem = menu.addItem(withTitle: "Focus Pane Left", action: #selector(Target.focusLeft(_:)), keyEquivalent: eq)
        optItem.target = target
        optItem.keyEquivalentModifierMask = [.command, .option]
        let ctrlItem = menu.addItem(withTitle: "Focus Pane Left", action: #selector(Target.focusLeft(_:)), keyEquivalent: eq)
        ctrlItem.target = target
        ctrlItem.keyEquivalentModifierMask = [.command, .control]
        ctrlItem.isAlternate = true

        let optEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option, .numericPad, .function],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            characters: eq,
            charactersIgnoringModifiers: eq,
            isARepeat: false,
            keyCode: 0x7B
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: optEvent))
        XCTAssertEqual(target.calls, 1)

        let ctrlEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .control, .numericPad, .function],
            timestamp: 2,
            windowNumber: 0,
            context: nil,
            characters: eq,
            charactersIgnoringModifiers: eq,
            isARepeat: false,
            keyCode: 0x7B
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: ctrlEvent))
        XCTAssertEqual(target.calls, 2)
    }

    @MainActor
    private func drainMainQueue() {
        let queueDrained = XCTestExpectation(description: "main queue drained")
        DispatchQueue.main.async { queueDrained.fulfill() }
        XCTAssertEqual(XCTWaiter.wait(for: [queueDrained], timeout: 1), .completed)
    }

    @MainActor
    func testTabHostViewMultiOmpSwitchIsInstantAndIsolated() throws {
        _ = NSApplication.shared

        func makePopulatedTsp(turns: Int, idPrefix: String) -> (TspSession, TspSurfaceView) {
            let session = TspSession(role: .authoritative) { _ in }
            session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            session.handleApcPayload(Data(#"o;{"id":"s:\#(idPrefix)","mode":"inline","title":"omp","role":"omp.session","font":"sans"}"#.utf8))
            var ops: [String] = [
                #"["add","main","s:\#(idPrefix)",null,{"id":"main","k":"col"}]"#,
                #"["add","dock","s:\#(idPrefix)",null,{"id":"dock","k":"col"}]"#,
                #"["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}]},{"id":"bar","k":"status","p":{"role":"omp.status"},"c":[{"id":"seg1","k":"seg","p":{"text":"main","icon":"branch","tone":"success"}},{"id":"seg2","k":"seg","p":{"text":"gemini-4-neon","icon":"model","tone":"info"}}]}]}]"#,
                #"["focus","input"]"#,
            ]
            for i in 0..<turns {
                ops.append(#"["add","u\#(i)","main",null,{"id":"u\#(i)","k":"card","p":{"role":"omp.user","tone":"user"},"c":[{"id":"u\#(i)/md","k":"md","p":{"text":"Turn \#(i): verify instant tab switching across multiple omp panes."}}]}]"#)
                ops.append(#"["add","a\#(i)","main",null,{"id":"a\#(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"a\#(i)/t","k":"tool","p":{"title":"read cterm/TerminalWindowController.swift","status":"done","tone":"success","summary":"1638 lines","collapsed":true},"c":[{"id":"a\#(i)/t/body","k":"code","p":{"lang":"swift","text":"let v = \#(i)"}}]},{"id":"a\#(i)/md","k":"md","p":{"text":"Turn \#(i) response:\n\n```swift\nlet x = \#(i)\n```"}},{"id":"a\#(i)/u","k":"row","p":{"role":"omp.turn.usage"},"c":[{"id":"a\#(i)/u/s","k":"text","p":{"text":"1.2s · 4.1k tok"}}]}]}]"#)
            }
            let frame = #"f;{"sf":"s:\#(idPrefix)","s":1,"ops":["# + ops.joined(separator: ",") + "]}"
            session.handleApcPayload(Data(frame.utf8))
            let view = TspSurfaceView(session: session)
            view.workingDirectoryProvider = { "~/src/cterm" }
            view.sessionNameProvider = { "Perf \(idPrefix)" }
            session.onUpdate = { [weak view] in view?.scheduleRender() }
            return (session, view)
        }

        func countTrackingAreas(_ v: NSView) -> Int {
            v.trackingAreas.count + v.subviews.reduce(0) { $0 + countTrackingAreas($1) }
        }

        func makeTab(prefix: String, panes: Int, turns: Int) -> (PaneTree<NSView>, [(TspSession, TspSurfaceView)], [NSView]) {
            var leaves: [NSView] = []
            var tsps: [(TspSession, TspSurfaceView)] = []
            for p in 0..<panes {
                let leaf = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
                let tsp = makePopulatedTsp(turns: turns, idPrefix: "\(prefix)p\(p)")
                tsp.1.isActivePaneProvider = { p == 0 }
                leaves.append(leaf)
                tsps.append(tsp)
            }
            let tree = PaneTree(root: leaves[0])
            for p in 1..<panes {
                _ = tree.split(leaves[p - 1], with: leaves[p], axis: p % 2 == 1 ? .sideBySide : .stacked)
            }
            for p in 0..<panes {
                tree.installTspOverlay(tsps[p].1, for: leaves[p])
            }
            return (tree, tsps, leaves)
        }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        container.wantsLayer = true
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = container

        let tabA = makeTab(prefix: "A", panes: 3, turns: 50)
        let tabB = makeTab(prefix: "B", panes: 3, turns: 50)
        let rootA = try XCTUnwrap(tabA.0.rootViewController?.view)
        let rootB = try XCTUnwrap(tabB.0.rootViewController?.view)

        let hostA = TabHostView(frame: container.bounds)
        hostA.mount(rootA)
        let hostB = TabHostView(frame: container.bounds)
        hostB.mount(rootB)
        container.addSubview(hostA)
        container.addSubview(hostB)

        rootA.layoutSubtreeIfNeeded()
        for (_, v) in tabA.1 { v.renderNow() }
        rootB.layoutSubtreeIfNeeded()
        for (_, v) in tabB.1 { v.renderNow() }
        hostB.isTabActive = false
        for (_, v) in tabB.1 { v.setOccluded(true) }
        window.displayIfNeeded()
        CATransaction.flush()

        // 1. Per-turn tracking areas must stay bounded (shared tracking area + single dynamic tooltip owner).
        XCTAssertLessThanOrEqual(countTrackingAreas(hostA), 45)
        XCTAssertLessThanOrEqual(countTrackingAreas(hostB), 45)

        // 2. Inactive TabHostView blocks hit-testing, accessibility, and ViewLayoutAudit.
        XCTAssertNil(hostB.hitTest(NSPoint(x: 200, y: 200)))
        XCTAssertNotNil(hostA.hitTest(NSPoint(x: 200, y: 200)))
        XCTAssertEqual(hostB.accessibilityChildren()?.count, 0)
        XCTAssertFalse(TabHostView.isViewInActiveTab(tabB.2[0]))
        XCTAssertTrue(TabHostView.isViewInActiveTab(tabA.2[0]))
        let audit = ViewLayoutAudit.audit(container)
        XCTAssertTrue(audit.isClean, "Audit should be clean: \(audit)")
        // AppKit picks drop targets by registered types, not `hitTest`: only the visible tab may take drops.
        for (_, v) in tabB.1 {
            XCTAssertTrue(v.registeredDraggedTypes.isEmpty)
            XCTAssertTrue(v.nativeEditorView.registeredDraggedTypes.isEmpty)
        }
        for (_, v) in tabA.1 {
            XCTAssertTrue(v.registeredDraggedTypes.contains(.fileURL))
            XCTAssertTrue(v.nativeEditorView.registeredDraggedTypes.contains(.fileURL))
        }

        // 3. Unchanged composer metadata must NOT dirty occluded panes.
        for (_, v) in tabB.1 {
            v.refreshComposerMetadata()
            XCTAssertFalse(v.needsRenderWhenVisible)
        }

        // 4. Measure warm switches across 2 tabs x 3 omp panes x 50 turns.
        func switchTab(showB: Bool) -> Double {
            let t0 = ProcessInfo.processInfo.systemUptime
            let hideHost = showB ? hostA : hostB
            let showHost = showB ? hostB : hostA
            let hideTab = showB ? tabA : tabB
            let showTab = showB ? tabB : tabA

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hideHost.isTabActive = false
            showHost.isTabActive = true
            CATransaction.commit()

            for (_, v) in hideTab.1 { v.setOccluded(true) }
            for (idx, (_, v)) in showTab.1.enumerated() { v.setOccluded(false, catchUpStaggerIndex: idx) }
            _ = showTab.1[0].1.focusNativeEditorIfEligible()
            for sv in hideTab.0.splitViews { window.invalidateCursorRects(for: sv) }
            for sv in showTab.0.splitViews { window.invalidateCursorRects(for: sv) }
            window.displayIfNeeded()
            CATransaction.flush()
            return (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
        }

        var warmTotal = 0.0
        for iter in 0..<6 {
            warmTotal += switchTab(showB: iter % 2 == 0)
        }
        let warmAvgMs = warmTotal / 6.0
        print(String(format: "PERF_INSTANT_TAB_SWITCH warmAvg=%.3fms", warmAvgMs))
        XCTAssertLessThan(warmAvgMs, 10.0, "Warm multi-omp tab switch should be instant (<10ms), got \(warmAvgMs)ms")
        // After switching back to A, B's drop targets are gone again and A's restored.
        XCTAssertTrue(tabB.1.allSatisfy { $0.1.registeredDraggedTypes.isEmpty })
        XCTAssertTrue(tabA.1.allSatisfy { $0.1.nativeEditorView.registeredDraggedTypes.contains(.fileURL) })

        // 5. Dirty switch: background streaming updates arrive on ALL 3 occluded panes in tab B.
        for (i, (sess, v)) in tabB.1.enumerated() {
            v.setOccluded(true)
            sess.handleApcPayload(Data(#"f;{"sf":"s:Bp\#(i)","s":2,"ops":[["text","a49/md","append"," BACKGROUND_STREAM_MARKER"]]}"#.utf8))
            XCTAssertTrue(v.needsRenderWhenVisible)
        }
        let dirtySwitchMs = switchTab(showB: true)
        print(String(format: "PERF_INSTANT_TAB_SWITCH dirtySwitch=%.3fms", dirtySwitchMs))
        XCTAssertLessThan(dirtySwitchMs, 10.0, "Dirty multi-omp tab switch must not block on synchronous renderNow, got \(dirtySwitchMs)ms")
        XCTAssertTrue(tabB.1[0].1.isRenderScheduled, "Focused dirty pane should schedule deferred catch-up render")

        // Wait for staggered catch-up renders to complete and verify content updated.
        let catchUpExp = XCTestExpectation(description: "catch-up renders complete")
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { catchUpExp.fulfill() }
        XCTAssertEqual(XCTWaiter.wait(for: [catchUpExp], timeout: 1.0), .completed)
        for (_, v) in tabB.1 {
            XCTAssertFalse(v.isRenderScheduled)
            XCTAssertFalse(v.needsRenderWhenVisible)
        }
        let updatedLabel = ViewTreeDumper.findView(in: tabB.1[0].1, identifier: "a49/md")
        XCTAssertNotNil(updatedLabel)
    }

}
