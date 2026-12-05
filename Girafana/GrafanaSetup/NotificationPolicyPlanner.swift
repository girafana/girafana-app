import Foundation

/// Where the Instant Push contact point goes in Grafana's notification policy tree, kept as raw
/// JSON so a read-change-write leaves every other field as it was. The tree is the default policy
/// (`receiver`) with its nested policies under `routes`, as the provisioning API has it; the
/// versioned API's `spec.routes` fit the same shape.
///
/// Instant Push gets a policy without matchers, first under the default policy, with Continue
/// matching on, so the user's own policies still run. That alone would change one thing: an alert
/// that matches no other policy would stop reaching the default contact point, because Grafana
/// (like Alertmanager) only uses a parent policy when none of its children matched. So the plan
/// keeps that fallback:
/// - When none of the user's policies has Continue on, a last policy without matchers sends what
///   nothing else matched to the default contact point.
/// - When one does, the user's policies move under one policy without matchers that uses the
///   default contact point, which then routes exactly as the default policy did.
///
/// Only the exact policy Instant Push adds, in first place, counts as its own. When the default
/// policy or any other policy sends to the contact point, the user already decides which alerts
/// reach it, so the plan leaves the tree alone.
enum NotificationPolicyPlanner {
    typealias Route = [String: JSONValue]

    enum Plan: Equatable {
        /// Instant Push's policy is already there, first.
        case unchanged
        /// The default policy, or one of the user's own, already sends alerts to the contact point.
        case routedByUser
        /// The tree with Instant Push's policy added first.
        case add(Route)
    }

    /// Settings a child policy can override. A policy without any of them inherits its parent's.
    private static let overrideKeys = [
        "group_by", "group_wait", "group_interval", "repeat_interval",
        "mute_time_intervals", "active_time_intervals",
    ]

    static func plan(receiver: String, tree: Route) -> Plan {
        let children = routes(of: tree)
        if let first = children.first, isInstantPush(first, receiver: receiver) { return .unchanged }
        // Instant Push's policy further down misses what a policy above it catches; the plan moves
        // it first.
        let others = children.filter { !isInstantPush($0, receiver: receiver) }
        if tree["receiver"]?.stringValue == receiver || sendsTo(receiver, others) { return .routedByUser }
        return .add(addingInstantPush(receiver: receiver, to: tree))
    }

    static func addingInstantPush(receiver: String, to tree: Route) -> Route {
        var updated = removingInstantPush(receiver: receiver, from: tree)
        let defaultReceiver = updated["receiver"]?.stringValue ?? ""
        let own = routes(of: updated)
        let push: Route = ["receiver": .string(receiver), "continue": .bool(true)]

        var newRoutes: [Route] = [push]
        if own.contains(where: continues) {
            newRoutes.append([
                "receiver": .string(defaultReceiver),
                "routes": .array(own.map(JSONValue.object)),
            ])
        } else {
            newRoutes += own
            let catchesEverything = own.contains { !hasMatchers($0) }
            if !catchesEverything {
                newRoutes.append(["receiver": .string(defaultReceiver)])
            }
        }
        updated["routes"] = .array(newRoutes.map(JSONValue.object))
        return updated
    }

    /// Takes out the Instant Push policy and the fallback `addingInstantPush` put in. Both steps
    /// only remove what routes the same with or without it.
    static func removingInstantPush(receiver: String, from tree: Route) -> Route {
        var updated = tree
        let defaultReceiver = tree["receiver"]?.stringValue ?? ""
        var children = routes(of: tree).filter { !isInstantPush($0, receiver: receiver) }

        if children.count == 1,
           isPlainCatchAll(children[0], defaultReceiver: defaultReceiver),
           !routes(of: children[0]).isEmpty
        {
            // The wrapper around the user's own policies.
            children = routes(of: children[0])
        } else if let last = children.last,
                  isPlainCatchAll(last, defaultReceiver: defaultReceiver),
                  routes(of: last).isEmpty,
                  !children.dropLast().contains(where: continues)
        {
            // The fallback to the default contact point.
            children.removeLast()
        }

        if children.isEmpty {
            updated.removeValue(forKey: "routes")
        } else {
            updated["routes"] = .array(children.map(JSONValue.object))
        }
        return updated
    }

    /// The tree without `provenance` fields, which Grafana sets itself and which a write
    /// shouldn't carry.
    static func strippingProvenance(_ route: Route) -> Route {
        var stripped = route
        stripped.removeValue(forKey: "provenance")
        if let children = route["routes"]?.arrayValue {
            stripped["routes"] = .array(children.map { child in
                guard let object = child.objectValue else { return child }
                return .object(strippingProvenance(object))
            })
        }
        return stripped
    }

    // MARK: Route checks

    static func routes(of route: Route) -> [Route] {
        route["routes"]?.arrayValue?.compactMap(\.objectValue) ?? []
    }

    /// Exactly the policy `addingInstantPush` adds: no matchers, nothing nested, no timings of its own.
    private static func isInstantPush(_ route: Route, receiver: String) -> Bool {
        route["receiver"]?.stringValue == receiver
            && continues(route)
            && !hasMatchers(route)
            && routes(of: route).isEmpty
            && !overrideKeys.contains { isSet(route[$0]) }
    }

    private static func sendsTo(_ receiver: String, _ routes: [Route]) -> Bool {
        routes.contains { $0["receiver"]?.stringValue == receiver || sendsTo(receiver, Self.routes(of: $0)) }
    }

    private static func continues(_ route: Route) -> Bool {
        route["continue"] == .bool(true)
    }

    private static func hasMatchers(_ route: Route) -> Bool {
        ["object_matchers", "matchers", "match", "match_re"].contains { isSet(route[$0]) }
    }

    /// A policy that matches everything, stops there, and routes the way the default policy does.
    private static func isPlainCatchAll(_ route: Route, defaultReceiver: String) -> Bool {
        let receiver = route["receiver"]?.stringValue ?? defaultReceiver
        return receiver == defaultReceiver
            && !hasMatchers(route)
            && !continues(route)
            && !overrideKeys.contains { isSet(route[$0]) }
    }

    private static func isSet(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null: return false
        case .array(let items): return !items.isEmpty
        case .object(let fields): return !fields.isEmpty
        case .string(let text): return !text.isEmpty
        case .bool, .number: return true
        }
    }
}
