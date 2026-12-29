// MIT License
// Copyright (c) 2021-2026 LinearMouse

import ApplicationServices
@testable import LinearMouse
import XCTest

final class AutoScrollAccessibilityActivationClassifierTests: XCTestCase {
    func testPressableHitPreservesNativeEventWithoutRetry() {
        let hit = AutoScrollActivationHit.pressable(path: ["AXButton[press]"])

        XCTAssertTrue(hit.isPressable)
        XCTAssertFalse(hit.requiresRetry)
        XCTAssertEqual(hit.summary, "pressable")
    }

    func testAccessibilityFailureIsNonPressableWithDiagnostic() {
        let hit = AutoScrollActivationHit.nonPressable(
            diagnostic: "role.cannotComplete",
            path: ["AXGroup"]
        )

        XCTAssertFalse(hit.isPressable)
        XCTAssertTrue(hit.requiresRetry)
        XCTAssertEqual(hit.summary, "nonPressable.role.cannotComplete")
    }

    func testAutoScrollStartsOnlyForNonPressableOrUnavailableHit() {
        XCTAssertFalse(AutoScrollTransformer.shouldStartAutoScroll(for: .pressable(path: [])))
        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: .nonPressable(
            diagnostic: nil,
            path: []
        )))
        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: nil))
    }

    func testPressableActivationElementAcceptsExplicitControls() {
        XCTAssertTrue(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXLink",
            actions: []
        ))
        XCTAssertTrue(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXButton",
            actions: [kAXPressAction as String]
        ))
        XCTAssertTrue(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXCheckBox",
            actions: [kAXPressAction as String]
        ))
        XCTAssertTrue(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXComboBox",
            actions: [kAXPressAction as String]
        ))
    }

    func testPressableActivationElementRejectsGenericGroupEvenWithPressAction() {
        XCTAssertFalse(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXGroup",
            actions: [kAXPressAction as String]
        ))
    }

    func testPressableActivationElementRejectsControlWithoutPressActionWhenNeeded() {
        XCTAssertFalse(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: "AXButton",
            actions: []
        ))
        XCTAssertFalse(AutoScrollAccessibilityActivationClassifier.isPressableActivationElement(
            role: nil,
            actions: [kAXPressAction as String]
        ))
    }

    func testNativeNonPressableHitDoesNotRetry() {
        let elementQuery = AccessibilityElementQuerySpy(role: "AXStaticText")
        let classifier = AutoScrollAccessibilityActivationClassifier(elementQuery: elementQuery)

        let classification = classifier.classify(at: CGPoint(x: 100, y: 100))

        XCTAssertFalse(classification.resolved.hit.isPressable)
        XCTAssertEqual(elementQuery.hitTestCount, 1)
        XCTAssertEqual(elementQuery.actionNamesCount, 0)
    }

    func testNativeScrollAreaDoesNotTriggerBrowserRetry() {
        let elementQuery = AccessibilityElementQuerySpy(role: "AXScrollArea")
        let classifier = AutoScrollAccessibilityActivationClassifier(elementQuery: elementQuery)

        let classification = classifier.classify(at: CGPoint(x: 100, y: 100))

        XCTAssertFalse(classification.resolved.hit.isPressable)
        XCTAssertEqual(elementQuery.hitTestCount, 1)
    }

    func testChromeVerticalTabDragHandlerPreservesMiddleClick() {
        let hit = classifyTabStripPath(chromeVerticalTabDragHandlerPath)

        XCTAssertFalse(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
        XCTAssertFalse(hit.requiresRetry)
    }

    func testWebContentWithMatchingDragHandlerClassesStillAllowsAutoScroll() {
        var path = chromeVerticalTabDragHandlerPath
        path.insert(.init(role: "AXWebArea"), at: 2)

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: classifyTabStripPath(path)))
    }

    func testDragHandlerOutsideVerticalTabStripStillAllowsAutoScroll() {
        var path = chromeVerticalTabDragHandlerPath
        path[1] = .init(role: "AXGroup", domClass: "OtherTabStrip")

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: classifyTabStripPath(path)))
    }

    func testDragHandlerWithNonGroupParentStillAllowsAutoScroll() {
        var path = chromeVerticalTabDragHandlerPath
        path[1] = .init(role: "AXStaticText", domClass: "VerticalTabStripRegionView")

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: classifyTabStripPath(path)))
    }

    func testVerticalTabDragHandlerWithoutWindowStillAllowsAutoScroll() {
        let path = Array(chromeVerticalTabDragHandlerPath.prefix(2))

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: classifyTabStripPath(path)))
    }

    private var chromeVerticalTabDragHandlerPath: [AccessibilityElementQuerySpy.Node] {
        [
            .init(role: "AXGroup", domClass: "TabDragHandler"),
            .init(role: "AXGroup", domClass: "VerticalTabStripRegionView"),
            .init(role: "AXGroup", domClass: "BrowserView"),
            .init(role: "AXGroup", domClass: "BrowserFrameView"),
            .init(role: "AXGroup", domClass: "NonClientView", actions: ["AXShowMenu"]),
            .init(role: "AXGroup", domClass: "BrowserRootView"),
            .init(role: "AXWindow", subrole: "AXStandardWindow", actions: ["AXRaise"]),
            .init(role: "AXApplication")
        ]
    }

    func testChromiumVerticalTabStripBypassesAutoScrollThroughNativeScrollArea() {
        let hit = classifyTabStripPath([
            .init(role: "AXGroup", domClass: "UnpinnedTabContainerView"),
            .init(role: "AXScrollArea", domClass: "ScrollView"),
            .init(role: "AXGroup", domClass: "TabStripView"),
            .init(role: "AXTabGroup", domClass: "VerticalTabStripRegionView"),
            .init(role: "AXWindow")
        ])

        XCTAssertFalse(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
        XCTAssertFalse(hit.requiresRetry)
    }

    func testWebTabListWithMatchingClassStillAllowsAutoScroll() {
        let hit = classifyTabStripPath([
            .init(role: "AXStaticText"),
            .init(role: "AXScrollArea"),
            .init(role: "AXTabGroup", domClass: "VerticalTabStripRegionView"),
            .init(role: "AXWebArea"),
            .init(role: "AXWindow")
        ])

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
    }

    func testUnrelatedTabGroupInNativeScrollAreaStillAllowsAutoScroll() {
        let hit = classifyTabStripPath([
            .init(role: "AXScrollArea"),
            .init(role: "AXTabGroup", domClass: "OtherTabGroup"),
            .init(role: "AXWindow")
        ])

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
    }

    func testVerticalTabStripClassOnNonTabGroupStillAllowsAutoScroll() {
        let hit = classifyTabStripPath([
            .init(role: "AXScrollArea"),
            .init(role: "AXGroup", domClass: "VerticalTabStripRegionView"),
            .init(role: "AXWindow")
        ])

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
    }

    func testVerticalTabStripCandidateWithoutWindowStillAllowsAutoScroll() {
        let hit = classifyTabStripPath([
            .init(role: "AXScrollArea"),
            .init(role: "AXTabGroup", domClass: "VerticalTabStripRegionView")
        ])

        XCTAssertTrue(AutoScrollTransformer.shouldStartAutoScroll(for: hit))
    }

    private func classifyTabStripPath(
        _ path: [AccessibilityElementQuerySpy.Node]
    ) -> AutoScrollActivationHit {
        let query = AccessibilityElementQuerySpy(path: path)
        return AutoScrollAccessibilityActivationClassifier(elementQuery: query) {}
            .classify(at: CGPoint(x: 100, y: 100))
            .resolved
            .hit
    }

    func testWebContentNonPressableHitRetriesOriginalPointOnce() {
        let elementQuery = AccessibilityElementQuerySpy(role: "AXWebArea")
        var retryDelayCount = 0
        let classifier = AutoScrollAccessibilityActivationClassifier(
            elementQuery: elementQuery
        ) {
            retryDelayCount += 1
        }
        let point = CGPoint(x: 100, y: 100)

        let classification = classifier.classify(at: point)

        XCTAssertFalse(classification.resolved.hit.isPressable)
        XCTAssertEqual(elementQuery.hitTestCount, 2)
        XCTAssertEqual(elementQuery.hitTestPoints, [point, point])
        XCTAssertEqual(retryDelayCount, 1)
        XCTAssertEqual(elementQuery.actionNamesCount, 0)
    }

    func testWebContentRetryCanResolvePressableAtOriginalPoint() {
        let elementQuery = AccessibilityElementQuerySpy(rolesByHit: ["AXWebArea", "AXLink"])
        let point = CGPoint(x: 100, y: 100)
        let classifier = AutoScrollAccessibilityActivationClassifier(
            elementQuery: elementQuery
        ) {}

        let classification = classifier.classify(at: point)

        XCTAssertFalse(classification.initial.hit.isPressable)
        XCTAssertTrue(classification.resolved.hit.isPressable)
        XCTAssertEqual(classification.resolved.point, point)
        XCTAssertEqual(elementQuery.hitTestPoints, [point, point])
    }

    func testTransientHitTestFailureRetriesOriginalPoint() {
        let elementQuery = AccessibilityElementQuerySpy(
            role: "AXLink",
            initialHitTestFailure: .notImplemented
        )
        let point = CGPoint(x: 100, y: 100)
        let classifier = AutoScrollAccessibilityActivationClassifier(
            elementQuery: elementQuery
        ) {}

        let classification = classifier.classify(at: point)

        XCTAssertEqual(classification.initial.hit.summary, "nonPressable.hitTest.notImplemented")
        XCTAssertTrue(classification.resolved.hit.isPressable)
        XCTAssertEqual(elementQuery.hitTestPoints, [point, point])
    }

    func testCannotCompleteHitTestFailureRetriesOriginalPoint() {
        let elementQuery = AccessibilityElementQuerySpy(
            role: "AXLink",
            initialHitTestFailure: .cannotComplete
        )
        let point = CGPoint(x: 100, y: 100)
        let classifier = AutoScrollAccessibilityActivationClassifier(
            elementQuery: elementQuery
        ) {}

        let classification = classifier.classify(at: point)

        XCTAssertEqual(classification.initial.hit.summary, "nonPressable.hitTest.cannotComplete")
        XCTAssertTrue(classification.resolved.hit.isPressable)
        XCTAssertEqual(elementQuery.hitTestPoints, [point, point])
    }

    func testPermanentHitTestFailureDoesNotRetry() {
        let elementQuery = AccessibilityElementQuerySpy(
            role: "AXLink",
            initialHitTestFailure: .invalidUIElement
        )
        var retryDelayCount = 0
        let point = CGPoint(x: 100, y: 100)
        let classifier = AutoScrollAccessibilityActivationClassifier(
            elementQuery: elementQuery
        ) {
            retryDelayCount += 1
        }

        let classification = classifier.classify(at: point)

        XCTAssertEqual(classification.resolved.hit.summary, "nonPressable.hitTest.invalidUIElement")
        XCTAssertEqual(elementQuery.hitTestPoints, [point])
        XCTAssertEqual(retryDelayCount, 0)
    }
}

private final class AccessibilityElementQuerySpy: AccessibilityElementQuerying {
    struct Node {
        let role: String
        var domClass: String?
        var subrole: String?
        var actions: [String] = []
    }

    private let element = AXUIElementCreateSystemWide()
    private let rolesByHit: [String]
    private let initialHitTestFailure: AXError?
    private var nodes: [Node] = []
    private var pathElements: [AXUIElement] = []

    private(set) var hitTestCount = 0
    private(set) var hitTestPoints: [CGPoint] = []
    private(set) var actionNamesCount = 0

    init(role: String, initialHitTestFailure: AXError? = nil) {
        rolesByHit = [role]
        self.initialHitTestFailure = initialHitTestFailure
    }

    init(rolesByHit: [String]) {
        self.rolesByHit = rolesByHit
        initialHitTestFailure = nil
    }

    convenience init(path: [Node]) {
        self.init(role: path[0].role)
        nodes = path
        pathElements = path.indices.map { AXUIElementCreateApplication(pid_t($0 + 1)) }
    }

    func systemWideElement(at point: CGPoint) -> AccessibilityQueryResult<AXUIElement?> {
        hitTestCount += 1
        hitTestPoints.append(point)
        if hitTestCount == 1, let initialHitTestFailure {
            return .failure(initialHitTestFailure)
        }
        return .success(pathElements.first ?? element)
    }

    func element(at _: CGPoint, in _: AXUIElement) -> AccessibilityQueryResult<AXUIElement?> {
        XCTFail("Unexpected rooted hit test")
        return .success(nil)
    }

    func requiredStringValue(of attribute: CFString, on element: AXUIElement) -> AccessibilityQueryResult<String?> {
        XCTAssertEqual(attribute, kAXRoleAttribute as CFString)
        if let index = pathIndex(of: element) {
            return .success(nodes[index].role)
        }
        let roleIndex = min(max(hitTestCount - 1, 0), rolesByHit.count - 1)
        return .success(rolesByHit[roleIndex])
    }

    func optionalStringValue(of attribute: CFString, on element: AXUIElement) -> AccessibilityQueryResult<String?> {
        guard attribute == kAXSubroleAttribute as CFString, let index = pathIndex(of: element) else {
            return .success(nil)
        }
        return .success(nodes[index].subrole)
    }

    func optionalElementValue(
        of attribute: CFString,
        on element: AXUIElement
    ) -> AccessibilityQueryResult<AXUIElement?> {
        guard attribute == kAXParentAttribute as CFString,
              let index = pathIndex(of: element),
              index + 1 < pathElements.count else {
            return .success(nil)
        }
        return .success(pathElements[index + 1])
    }

    // swiftlint:disable discouraged_optional_collection
    func optionalElementArrayValue(
        of _: CFString,
        on _: AXUIElement
    ) -> AccessibilityQueryResult<[AXUIElement]?> {
        .success(nil)
    }

    // swiftlint:enable discouraged_optional_collection

    func optionalAttributeValue(
        of attribute: CFString,
        on element: AXUIElement
    ) -> AccessibilityQueryResult<CFTypeRef?> {
        guard attribute == "AXDOMClassList" as CFString,
              let index = pathIndex(of: element),
              let domClass = nodes[index].domClass else {
            return .success(nil)
        }
        return .success([domClass] as CFArray)
    }

    private func pathIndex(of element: AXUIElement) -> Int? {
        pathElements.firstIndex { CFEqual($0, element) }
    }

    func optionalPointValue(of _: CFString, on _: AXUIElement) -> AccessibilityQueryResult<CGPoint?> {
        .success(nil)
    }

    func optionalSizeValue(of _: CFString, on _: AXUIElement) -> AccessibilityQueryResult<CGSize?> {
        .success(nil)
    }

    func optionalFrameValue(of _: AXUIElement) -> AccessibilityQueryResult<CGRect?> {
        .success(nil)
    }

    func optionalActionNames(of element: AXUIElement) -> AccessibilityQueryResult<[String]> {
        actionNamesCount += 1
        return .success(pathIndex(of: element).map { nodes[$0].actions } ?? [])
    }
}
