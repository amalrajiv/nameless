public import WebKit

/// Compiles Nameless's content rules and hands them to every new web view.
///
/// Fail-closed: until `state` is `.ready`, `ruleLists` is nil and the app creates no tabs (ISO-01:
/// rule lists are set before the first web view exists). Compilation is local; no network.
@MainActor
public final class ContentShield {
    public enum State: Equatable {
        case notLoaded
        case loading
        case ready
        case failed(identifier: String)
    }

    public private(set) var state: State = .notLoaded
    public private(set) var ruleLists: [WKContentRuleList]?
    private let lists: [BuiltInRules.RuleList]

    public init(lists: [BuiltInRules.RuleList] = BuiltInRules.all) {
        self.lists = lists
    }

    /// Compiles every list. Any failure leaves the shield unusable (no partial rule sets).
    public func load() async {
        guard state != .ready, state != .loading else { return }
        state = .loading
        let store = WKContentRuleListStore.default()!
        var compiled: [WKContentRuleList] = []
        for list in lists {
            guard let ruleList = try? await store.compileContentRuleList(forIdentifier: list.identifier, encodedContentRuleList: list.json) else {
                state = .failed(identifier: list.identifier)
                ruleLists = nil
                return
            }
            compiled.append(ruleList)
        }
        ruleLists = compiled
        state = .ready
    }
}
