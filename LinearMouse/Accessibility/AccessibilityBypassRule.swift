// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics

struct AccessibilityBypassRule {
    let name: String
    let conditions: [AccessibilityBypassCondition]
    let requiresNativeWindow: Bool

    init(name: String, conditions: [AccessibilityBypassCondition], requiresNativeWindow: Bool = false) {
        self.name = name
        self.conditions = conditions
        self.requiresNativeWindow = requiresNativeWindow
    }
}

extension AccessibilityBypassRule {
    static let autoScrollRules: [AccessibilityBypassRule] = [
        AccessibilityBypassRule(
            name: "standardWindowTitleBar",
            conditions: [
                .role("AXWindow"),
                .pointInStandardWindowTitleBar
            ]
        ),
        AccessibilityBypassRule(
            name: "chromiumFullWindowGroupHitTestHole",
            conditions: [
                .depth(0),
                .role("AXGroup"),
                .subrole(nil),
                .actionsEmpty,
                .noScrollabilitySignal,
                .noChildContainingPoint,
                .parentRole("AXWindow"),
                .frameMatchesParent,
                .domClassListContainsSuffix("BrowserRootView")
            ]
        ),
        // Chromium can expose this drag-only overlay instead of the underlying tab during AX hit testing.
        AccessibilityBypassRule(
            name: "chromiumTabStripDragContextHitTestHole",
            conditions: [
                .domClassListContains("TabStrip::TabDragContextImpl")
            ]
        ),
        // Chrome can expose the drag handler over the whole vertical strip.
        AccessibilityBypassRule(
            name: "chromiumVerticalTabStripDragHandler",
            conditions: [
                .depth(0),
                .role("AXGroup"),
                .actionsEmpty,
                .domClassListContains("TabDragHandler"),
                .parentRole("AXGroup"),
                .parentDOMClassListContains("VerticalTabStripRegionView")
            ],
            requiresNativeWindow: true
        ),
        // Retain the bypass when Chromium exposes a tab group above native scroll views.
        AccessibilityBypassRule(
            name: "chromiumVerticalTabStrip",
            conditions: [
                .role("AXTabGroup"),
                .domClassListContains("VerticalTabStripRegionView")
            ],
            requiresNativeWindow: true
        ),
        // Safari's Favorites bar exposes a bookmark's favicon as a sibling of the bookmark
        // button, so walking up from the icon never reaches the button.
        AccessibilityBypassRule(
            name: "safariFavoritesBarFavicon",
            conditions: [
                .depth(0),
                .role("AXImage"),
                .identifier("FaviconImageView"),
                .parentIdentifierHasPrefix("FavoritesBarView")
            ]
        )
    ]
}

enum AccessibilityBypassCondition {
    case depth(Int)
    case role(String)
    case subrole(String?)
    case identifier(String)
    case parentIdentifierHasPrefix(String)
    case actionsEmpty
    case noScrollabilitySignal
    case noChildContainingPoint
    case parentRole(String)
    case parentDOMClassListContains(String)
    case frameMatchesParent
    case domClassListContains(String)
    case domClassListContainsSuffix(String)
    case pointInStandardWindowTitleBar
}

struct AccessibilityBypassRuleContext {
    let point: CGPoint
}

struct AccessibilityBypassElementSnapshot {
    let depth: Int
    let role: String?
    let subrole: String?
    let identifier: String?
    let actions: [String]
    let frame: CGRect?
    let parentRole: String?
    let parentDOMClassList: [String]
    let parentIdentifier: String?
    let parentFrame: CGRect?
    let children: [AccessibilityBypassChildSnapshot]
    let hasVerticalScrollBar: Bool
    let hasHorizontalScrollBar: Bool
    let domClassList: [String]
    let standardWindowButtonFrames: [CGRect]

    init(
        depth: Int,
        role: String?,
        subrole: String? = nil,
        identifier: String? = nil,
        actions: [String] = [],
        frame: CGRect? = nil,
        parentRole: String? = nil,
        parentDOMClassList: [String] = [],
        parentIdentifier: String? = nil,
        parentFrame: CGRect? = nil,
        children: [AccessibilityBypassChildSnapshot] = [],
        hasVerticalScrollBar: Bool = false,
        hasHorizontalScrollBar: Bool = false,
        domClassList: [String] = [],
        standardWindowButtonFrames: [CGRect] = []
    ) {
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.actions = actions
        self.frame = frame
        self.parentRole = parentRole
        self.parentDOMClassList = parentDOMClassList
        self.parentIdentifier = parentIdentifier
        self.parentFrame = parentFrame
        self.children = children
        self.hasVerticalScrollBar = hasVerticalScrollBar
        self.hasHorizontalScrollBar = hasHorizontalScrollBar
        self.domClassList = domClassList
        self.standardWindowButtonFrames = standardWindowButtonFrames
    }
}

struct AccessibilityBypassChildSnapshot {
    let role: String?
    let frame: CGRect?

    init(role: String?, frame: CGRect? = nil) {
        self.role = role
        self.frame = frame
    }
}

struct AccessibilityBypassRuleMatcher {
    let rules: [AccessibilityBypassRule]
    let scrollableRoles: Set<String>

    func firstMatchingRule(
        for element: AccessibilityBypassElementSnapshot,
        in context: AccessibilityBypassRuleContext
    ) -> AccessibilityBypassRule? {
        rules.first { rule in
            matches(rule, element: element, context: context)
        }
    }

    private func matches(
        _ rule: AccessibilityBypassRule,
        element: AccessibilityBypassElementSnapshot,
        context: AccessibilityBypassRuleContext
    ) -> Bool {
        rule.conditions.allSatisfy { condition in
            matches(condition, element: element, context: context)
        }
    }

    private func matches(
        _ condition: AccessibilityBypassCondition,
        element: AccessibilityBypassElementSnapshot,
        context: AccessibilityBypassRuleContext
    ) -> Bool {
        switch condition {
        case let .depth(expectedDepth):
            return element.depth == expectedDepth
        case let .role(expectedRole):
            return element.role == expectedRole
        case let .subrole(expectedSubrole):
            return element.subrole == expectedSubrole
        case let .identifier(expectedIdentifier):
            return element.identifier == expectedIdentifier
        case let .parentIdentifierHasPrefix(expectedPrefix):
            return element.parentIdentifier?.hasPrefix(expectedPrefix) == true
        case .actionsEmpty:
            return element.actions.isEmpty
        case .noScrollabilitySignal:
            return !hasScrollabilitySignal(element)
        case .noChildContainingPoint:
            return !element.children.contains { child in
                child.frame?.contains(context.point) == true
            }
        case let .parentRole(expectedRole):
            return element.parentRole == expectedRole
        case let .parentDOMClassListContains(expectedClass):
            return element.parentDOMClassList.contains(expectedClass)
        case .frameMatchesParent:
            guard let frame = element.frame,
                  let parentFrame = element.parentFrame else {
                return false
            }

            return framesApproximatelyMatch(frame, parentFrame)
        case let .domClassListContains(expectedClass):
            return element.domClassList.contains(expectedClass)
        case let .domClassListContainsSuffix(expectedSuffix):
            return element.domClassList.contains { $0.hasSuffix(expectedSuffix) }
        case .pointInStandardWindowTitleBar:
            return pointIsInStandardWindowTitleBar(at: context.point, of: element)
        }
    }

    private func pointIsInStandardWindowTitleBar(
        at point: CGPoint,
        of element: AccessibilityBypassElementSnapshot
    ) -> Bool {
        guard let windowFrame = element.frame else {
            return false
        }

        let buttonCenterYs = element.standardWindowButtonFrames.compactMap { buttonFrame -> CGFloat? in
            guard buttonFrame.width > 0,
                  buttonFrame.height > 0,
                  windowFrame.contains(CGPoint(x: buttonFrame.midX, y: buttonFrame.midY)) else {
                return nil
            }

            return buttonFrame.midY
        }

        guard !buttonCenterYs.isEmpty else {
            return false
        }

        let titleBarCenterY = buttonCenterYs.reduce(0, +) / CGFloat(buttonCenterYs.count)
        let titleBarHeight = 2 * (titleBarCenterY - windowFrame.minY)
        guard titleBarHeight > 0,
              titleBarHeight <= windowFrame.height else {
            return false
        }

        let titleBarFrame = CGRect(
            x: windowFrame.minX,
            y: windowFrame.minY,
            width: windowFrame.width,
            height: titleBarHeight
        )
        return titleBarFrame.contains(point)
    }

    private func hasScrollabilitySignal(_ element: AccessibilityBypassElementSnapshot) -> Bool {
        if let role = element.role,
           scrollableRoles.contains(role) || role == "AXScrollBar" {
            return true
        }

        if element.hasVerticalScrollBar || element.hasHorizontalScrollBar {
            return true
        }

        return element.children.contains { child in
            child.role == "AXScrollBar"
        }
    }

    private func framesApproximatelyMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        let tolerance: CGFloat = 1
        return abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }
}
