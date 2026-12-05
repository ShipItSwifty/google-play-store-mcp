import Foundation

/// The environment switches that unlock groups of tools.
///
/// A tool lists the switches it needs (``ToolSpec/requiredCapabilities``); it is advertised and
/// served only when every one of them is on. Read tools need none, every other tool needs
/// ``Capability/writes``, and a group that must not be reachable through the ordinary write switch
/// alone adds its own. Adding another such switch is one more case here and a `requires:` on the
/// tools it guards; the catalog, dispatch, and refusal message follow from it.
extension PlayTools {

    enum Capability: String, CaseIterable, Sendable {
        /// `GOOGLE_PLAY_ENABLE_WRITES`: every tool that changes Play state.
        case writes
        /// `GOOGLE_PLAY_ENABLE_PURCHASE_WRITES`: refunds, cancellations, revocations, deferrals,
        /// acknowledgements, consumption, plan changes, and external transactions, which act on
        /// customers' purchases and money. Needed on top of ``writes``.
        case purchaseWrites
        /// `GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN`: inviting, changing, and removing developer account
        /// users, their per-app permission grants, and app signing key enrollment and rotation,
        /// which can lock people out of the account or change who can ship an app. Needed on top
        /// of ``writes``.
        case accountAdmin

        /// The variable that turns this switch on.
        var environmentVariable: String {
            switch self {
            case .writes: "GOOGLE_PLAY_ENABLE_WRITES"
            case .purchaseWrites: "GOOGLE_PLAY_ENABLE_PURCHASE_WRITES"
            case .accountAdmin: "GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN"
            }
        }

        /// What the switch unlocks, for the message that answers a disabled tool.
        var unlocks: String {
            switch self {
            case .writes: "the write tools"
            case .purchaseWrites: "the purchase, order, and refund write tools"
            case .accountAdmin: "the account administration tools (users, permission grants, and app signing keys)"
            }
        }
    }

    /// The switches the environment turns on. Each variable accepts `1`, `true`, or `yes`, in any
    /// case; anything else, or no variable, leaves its switch off.
    static func enabledCapabilities(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<Capability> {
        Set(
            Capability.allCases.filter { capability in
                guard let raw = environment[capability.environmentVariable]?.lowercased() else { return false }
                return raw == "1" || raw == "true" || raw == "yes"
            })
    }

    /// The switches on when only the ordinary write switch is considered.
    static func capabilities(writesEnabled: Bool) -> Set<Capability> {
        writesEnabled ? [.writes] : []
    }
}
