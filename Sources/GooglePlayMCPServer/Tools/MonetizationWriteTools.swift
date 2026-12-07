import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Product catalog write tools. None are edit-scoped: each change applies as soon as Google
/// accepts it, with no edit to commit and nothing to roll back, so none takes the commit
/// arguments.
extension PlayTools {

    /// Said in every catalog write result, so an agent does not go looking for a commit.
    static let appliedImmediately = "Applied immediately: catalog changes are not edit-scoped, so there is nothing to commit."

    // MARK: - Shared arguments

    static func actionArgument(_ actions: [String], _ description: String) -> ToolArgument {
        .string("action", description, required: true, allowedValues: actions)
    }

    static let latencyToleranceArgument = ToolArgument.string(
        "latencyTolerance",
        "How fast the change must reach users. Omit for Google's default, latency-sensitive (minutes); "
            + "LATENCY_TOLERANT allows up to about 24 hours for higher update throughput.",
        allowedValues: latencyToleranceNames)

    static let regionsVersionArgument = ToolArgument.string(
        "regionsVersion",
        "Regions version the body's regional prices follow (Google's regionsVersion.version), e.g. 2022/02. "
            + "play_convert_region_prices returns the current one.")

    static let updateMaskArgument = ToolArgument.string(
        "updateMask",
        "Comma-separated fields to change, e.g. listings,basePlans. Omit to change every top-level field the body sets.")

    static let allowMissingArgument = ToolArgument.boolean(
        "allowMissing", "Create the resource if it does not exist (Google then ignores updateMask).")

    static let confirmDeleteArgument = ToolArgument.boolean(
        "confirmDelete", "Must be true for action delete, once the user has agreed. Deletion cannot be undone.")

    /// The arguments every catalog write takes besides its action's own.
    private static let commonWriteArguments: Set<String> = ["packageName", "action"]

    // MARK: - Write tools

    static let monetizationWriteSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_manage_subscription",
            description: """
                Create, change, or delete a subscription. Takes effect immediately (not edit-scoped, no \
                commit). create: productId, body (a Subscription), regionsVersion; its base plans start \
                as drafts. update: patches the fields in updateMask (default: every top-level field body \
                sets); base plans are added, changed, or removed through the basePlans field, so send the \
                full basePlans list. delete: only for a subscription that never had a published base plan; \
                needs confirmDelete. Read play_list_subscriptions first and confirm with the user.
                """,
            arguments: [
                packageArgument,
                actionArgument(["create", "update", "delete"], "What to do."),
                .string("productId", "Subscription product id, e.g. premium_monthly.", required: true),
                .string(
                    "body",
                    """
                    For create and update: the Subscription as a JSON object, in Google's shape, e.g. \
                    {"listings":[{"languageCode":"en-US","title":"Premium"}],"basePlans":[{"basePlanId":"monthly",\
                    "autoRenewingBasePlanType":{"billingPeriodDuration":"P1M"},"regionalConfigs":[{"regionCode":"US",\
                    "price":{"currencyCode":"USD","units":"4","nanos":990000000}}]}]}. productId and packageName \
                    are filled in; if given they must match.
                    """),
                regionsVersionArgument,
                updateMaskArgument,
                allowMissingArgument,
                latencyToleranceArgument,
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["create", "update", "delete"])
            let productId = try arguments.require("productId")
            let ids = ["productId": productId]
            switch action {
            case "create":
                try rejectUnused(arguments, action: action, allowed: ["productId", "body", "regionsVersion"])
                let body = try resourceBody(arguments, identifiers: [("packageName", packageName), ("productId", productId)])
                let regionsVersion = try arguments.require("regionsVersion")
                let saved = try await client().createSubscription(
                    packageName: packageName, productId: productId, subscription: GooglePlaySubscription(json: body),
                    regionsVersion: regionsVersion)
                let output = ToolOutput.CatalogWrite(
                    packageName: packageName, resource: "subscription", action: action, ids: ids,
                    regionsVersion: regionsVersion, subscription: saved)
                return try .rendered(
                    "Created subscription \(productId) for \(packageName). New base plans are drafts until activated "
                        + "with play_manage_base_plan. \(appliedImmediately)\n" + summary(of: saved),
                    structured: output)
            case "update":
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["productId", "body", "regionsVersion", "updateMask", "allowMissing", "latencyTolerance"])
                let body = try resourceBody(arguments, identifiers: [("packageName", packageName), ("productId", productId)])
                let mask = try updateMask(arguments, body: body, fixed: ["packageName", "productId", "archived"])
                let regionsVersion = try arguments.require("regionsVersion")
                let saved = try await client().patchSubscription(
                    packageName: packageName, productId: productId, subscription: GooglePlaySubscription(json: body),
                    updateMask: mask, regionsVersion: regionsVersion, allowMissing: try arguments.bool("allowMissing"),
                    latencyTolerance: try latencyTolerance(arguments))
                let output = ToolOutput.CatalogWrite(
                    packageName: packageName, resource: "subscription", action: action, ids: ids, updateMask: mask,
                    regionsVersion: regionsVersion, subscription: saved)
                return try .rendered(
                    "Updated subscription \(productId) for \(packageName) (fields: \(mask)). \(appliedImmediately)\n"
                        + summary(of: saved),
                    structured: output)
            default:
                try rejectUnused(arguments, action: action, allowed: ["productId", "confirmDelete"])
                try requireConfirmation(
                    arguments, "confirmDelete",
                    "This permanently deletes subscription '\(productId)' of \(packageName). Google allows it only for a "
                        + "subscription that never had a published base plan.")
                let outcome = try await deleteOutcome {
                    try await client().deleteSubscription(packageName: packageName, productId: productId)
                }
                let text = deletionText(
                    outcome, confirmed: "Deleted subscription \(productId) of \(packageName).",
                    subject: "Subscription \(productId) of \(packageName)")
                return try .rendered(
                    "\(text) \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "subscription", action: action, ids: ids, deleteOutcome: outcome))
            }
        },

        ToolSpec(
            name: "play_manage_base_plan",
            description: """
                Change a subscription's base plan. Takes effect immediately (not edit-scoped, no commit). \
                activate: available to new subscribers. deactivate: closed to new subscribers, existing \
                ones keep it. delete: only a draft base plan, irreversible; needs confirmDelete. \
                migratePrices: moves existing subscribers on older price cohorts to the current price in \
                the regions given; Google notifies them, and it needs confirmPriceMigration. To create a \
                base plan or change its prices, update the subscription's basePlans with \
                play_manage_subscription.
                """,
            arguments: [
                packageArgument,
                actionArgument(["activate", "deactivate", "delete", "migratePrices"], "What to do."),
                .string("productId", "Subscription product id, e.g. premium_monthly.", required: true),
                .string("basePlanId", "Base plan id, e.g. monthly.", required: true),
                .string(
                    "body",
                    """
                    For migratePrices: a JSON object in Google's MigrateBasePlanPricesRequest shape, e.g. \
                    {"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z",\
                    "priceIncreaseType":"PRICE_INCREASE_TYPE_OPT_IN"}]}. Subscribers on prices set before that time move \
                    to the current price.
                    """),
                regionsVersionArgument,
                latencyToleranceArgument,
                confirmDeleteArgument,
                .boolean("confirmPriceMigration", "Must be true for migratePrices, once the user has agreed."),
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["activate", "deactivate", "delete", "migratePrices"])
            let productId = try arguments.require("productId")
            let basePlanId = try arguments.require("basePlanId")
            let ids = ["productId": productId, "basePlanId": basePlanId]
            let name = "base plan '\(basePlanId)' of subscription '\(productId)' (\(packageName))"
            switch action {
            case "activate", "deactivate":
                try rejectUnused(arguments, action: action, allowed: ["productId", "basePlanId", "latencyTolerance"])
                let tolerance = try latencyTolerance(arguments)
                let play = try client()
                let saved =
                    action == "activate"
                    ? try await play.activateBasePlan(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, latencyTolerance: tolerance)
                    : try await play.deactivateBasePlan(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, latencyTolerance: tolerance)
                let state = saved.basePlans.first { $0.basePlanId == basePlanId }?.state ?? "unknown"
                return try .rendered(
                    "\(action == "activate" ? "Activated" : "Deactivated") \(name); its state is now \(state). "
                        + appliedImmediately,
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "basePlan", action: action, ids: ids, subscription: saved))
            case "delete":
                try rejectUnused(arguments, action: action, allowed: ["productId", "basePlanId", "confirmDelete"])
                try requireConfirmation(
                    arguments, "confirmDelete", "This permanently deletes \(name). Google allows it only for a draft base plan.")
                let outcome = try await deleteOutcome {
                    try await client().deleteBasePlan(packageName: packageName, productId: productId, basePlanId: basePlanId)
                }
                let text = deletionText(
                    outcome, confirmed: "Deleted \(name).",
                    subject: "Base plan '\(basePlanId)' of subscription '\(productId)' (\(packageName))")
                return try .rendered(
                    "\(text) \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "basePlan", action: action, ids: ids, deleteOutcome: outcome))
            default:
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["productId", "basePlanId", "body", "regionsVersion", "latencyTolerance", "confirmPriceMigration"])
                let migrations = try priceMigrations(
                    arguments, packageName: packageName, productId: productId, basePlanId: basePlanId)
                let regionsVersion = try arguments.require("regionsVersion")
                let tolerance = try latencyTolerance(arguments)
                let regions = migrations.map { "\($0.regionCode) (before \($0.oldestAllowedPriceVersionTime))" }
                try requireConfirmation(
                    arguments, "confirmPriceMigration",
                    "This moves existing subscribers of \(name) on older prices to the current price in "
                        + "\(regions.joined(separator: ", ")). Google notifies every affected subscriber, and it cannot be undone.")
                try await client().migrateBasePlanPrices(
                    packageName: packageName, productId: productId, basePlanId: basePlanId,
                    regionalPriceMigrations: migrations, regionsVersion: regionsVersion, latencyTolerance: tolerance)
                return try .rendered(
                    "Started a price migration for \(name) in \(regions.joined(separator: ", ")); Google notifies the "
                        + "affected subscribers. \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "basePlan", action: action, ids: ids,
                        regionsVersion: regionsVersion, regionalPriceMigrations: migrations))
            }
        },

        ToolSpec(
            name: "play_manage_subscription_offer",
            description: """
                Create, change, activate, deactivate, or delete an offer on a subscription base plan (free \
                trials, introductory prices). Takes effect immediately (not edit-scoped, no commit). \
                create: body (a SubscriptionOffer) and regionsVersion; only auto-renewing base plans take \
                offers, and a new offer is a draft until activated. update: patches the fields in updateMask \
                (default: every top-level field body sets). deactivate closes it to new subscribers; \
                existing ones keep it. delete: only a draft offer; needs confirmDelete.
                """,
            arguments: [
                packageArgument,
                actionArgument(["create", "update", "activate", "deactivate", "delete"], "What to do."),
                .string("productId", "Subscription product id, e.g. premium_monthly.", required: true),
                .string("basePlanId", "Base plan id, e.g. monthly.", required: true),
                .string("offerId", "Offer id, e.g. intro-week.", required: true),
                .string(
                    "body",
                    """
                    For create and update: the SubscriptionOffer as a JSON object, in Google's shape, e.g. \
                    {"phases":[{"duration":"P1W","recurrenceCount":1,"regionalConfigs":[{"regionCode":"US","free":{}}]}],\
                    "regionalConfigs":[{"regionCode":"US","newSubscriberAvailability":true}],\
                    "targeting":{"acquisitionRule":{"scope":{"thisSubscription":{}}}}}. packageName, productId, \
                    basePlanId, and offerId are filled in; if given they must match.
                    """),
                regionsVersionArgument,
                updateMaskArgument,
                allowMissingArgument,
                latencyToleranceArgument,
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["create", "update", "activate", "deactivate", "delete"])
            let productId = try arguments.require("productId")
            let basePlanId = try arguments.require("basePlanId")
            let offerId = try arguments.require("offerId")
            let ids = ["productId": productId, "basePlanId": basePlanId, "offerId": offerId]
            let name = "offer '\(offerId)' of base plan '\(basePlanId)' of subscription '\(productId)' (\(packageName))"
            let identifiers = [
                ("packageName", packageName), ("productId", productId), ("basePlanId", basePlanId), ("offerId", offerId),
            ]
            let base = ["productId", "basePlanId", "offerId"]
            let saved: GooglePlaySubscriptionOffer
            var output = ToolOutput.CatalogWrite(packageName: packageName, resource: "subscriptionOffer", action: action, ids: ids)
            var verb: String
            switch action {
            case "create":
                try rejectUnused(arguments, action: action, allowed: Set(base + ["body", "regionsVersion"]))
                let body = try resourceBody(arguments, identifiers: identifiers)
                let regionsVersion = try arguments.require("regionsVersion")
                saved = try await client().createSubscriptionOffer(
                    packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId,
                    offer: GooglePlaySubscriptionOffer(json: body), regionsVersion: regionsVersion)
                output.regionsVersion = regionsVersion
                verb = "Created"
            case "update":
                try rejectUnused(
                    arguments, action: action,
                    allowed: Set(base + ["body", "regionsVersion", "updateMask", "allowMissing", "latencyTolerance"]))
                let body = try resourceBody(arguments, identifiers: identifiers)
                let mask = try updateMask(
                    arguments, body: body, fixed: ["packageName", "productId", "basePlanId", "offerId", "state"])
                let regionsVersion = try arguments.require("regionsVersion")
                saved = try await client().patchSubscriptionOffer(
                    packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId,
                    offer: GooglePlaySubscriptionOffer(json: body), updateMask: mask, regionsVersion: regionsVersion,
                    allowMissing: try arguments.bool("allowMissing"), latencyTolerance: try latencyTolerance(arguments))
                output.updateMask = mask
                output.regionsVersion = regionsVersion
                verb = "Updated (fields: \(mask))"
            case "activate", "deactivate":
                try rejectUnused(arguments, action: action, allowed: Set(base + ["latencyTolerance"]))
                let tolerance = try latencyTolerance(arguments)
                let play = try client()
                saved =
                    action == "activate"
                    ? try await play.activateSubscriptionOffer(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId,
                        latencyTolerance: tolerance)
                    : try await play.deactivateSubscriptionOffer(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId,
                        latencyTolerance: tolerance)
                verb = action == "activate" ? "Activated" : "Deactivated"
            default:
                try rejectUnused(arguments, action: action, allowed: Set(base + ["confirmDelete"]))
                try requireConfirmation(
                    arguments, "confirmDelete", "This permanently deletes \(name). Google allows it only for a draft offer.")
                let outcome = try await deleteOutcome {
                    try await client().deleteSubscriptionOffer(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId)
                }
                output.deleteOutcome = outcome
                let text = deletionText(
                    outcome, confirmed: "Deleted \(name).",
                    subject: "Offer '\(offerId)' of base plan '\(basePlanId)' of subscription '\(productId)' (\(packageName))")
                return try .rendered("\(text) \(appliedImmediately)", structured: output)
            }
            output.subscriptionOffer = saved
            return try .rendered(
                "\(verb) \(name); its state is now \(saved.state ?? "unknown"). \(appliedImmediately)", structured: output)
        },

        ToolSpec(
            name: "play_manage_one_time_product",
            description: """
                Create, change, or delete a one-time product (the current one-time product API). Takes \
                effect immediately (not edit-scoped, no commit). update patches the fields in updateMask \
                (default: every top-level field body sets); with allowMissing true it creates the product \
                if it does not exist. New purchase options start as drafts; activate them with \
                play_manage_purchase_options. delete needs confirmDelete.
                """,
            arguments: [
                packageArgument,
                actionArgument(["update", "delete"], "What to do. update also creates, with allowMissing."),
                .string("productId", "One-time product id, e.g. coins_100.", required: true),
                .string(
                    "body",
                    """
                    For update: the OneTimeProduct as a JSON object, in Google's shape, e.g. \
                    {"listings":[{"languageCode":"en-US","title":"100 coins","description":"A bag of coins"}],\
                    "purchaseOptions":[{"purchaseOptionId":"buy","buyOption":{"legacyCompatible":true},\
                    "regionalPricingAndAvailabilityConfigs":[{"regionCode":"US","price":{"currencyCode":"USD","units":"0",\
                    "nanos":990000000},"availability":"AVAILABLE"}]}]}. productId and packageName are filled in; if \
                    given they must match.
                    """),
                regionsVersionArgument,
                updateMaskArgument,
                allowMissingArgument,
                latencyToleranceArgument,
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["update", "delete"])
            let productId = try arguments.require("productId")
            let ids = ["productId": productId]
            if action == "delete" {
                try rejectUnused(arguments, action: action, allowed: ["productId", "latencyTolerance", "confirmDelete"])
                let tolerance = try latencyTolerance(arguments)
                try requireConfirmation(
                    arguments, "confirmDelete",
                    "This permanently deletes one-time product '\(productId)' of \(packageName) and its purchase options.")
                let outcome = try await deleteOutcome {
                    try await client().deleteOneTimeProduct(
                        packageName: packageName, productId: productId, latencyTolerance: tolerance)
                }
                let text = deletionText(
                    outcome, confirmed: "Deleted one-time product \(productId) of \(packageName).",
                    subject: "One-time product \(productId) of \(packageName)")
                return try .rendered(
                    "\(text) \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "oneTimeProduct", action: action, ids: ids, deleteOutcome: outcome))
            }
            try rejectUnused(
                arguments, action: action,
                allowed: ["productId", "body", "regionsVersion", "updateMask", "allowMissing", "latencyTolerance"])
            let body = try resourceBody(arguments, identifiers: [("packageName", packageName), ("productId", productId)])
            let mask = try updateMask(arguments, body: body, fixed: ["packageName", "productId", "regionsVersion"])
            let regionsVersion = try arguments.require("regionsVersion")
            let saved = try await client().patchOneTimeProduct(
                packageName: packageName, productId: productId, product: GooglePlayOneTimeProduct(json: body),
                updateMask: mask, regionsVersion: regionsVersion, allowMissing: try arguments.bool("allowMissing"),
                latencyTolerance: try latencyTolerance(arguments))
            let output = ToolOutput.CatalogWrite(
                packageName: packageName, resource: "oneTimeProduct", action: action, ids: ids, updateMask: mask,
                regionsVersion: regionsVersion, oneTimeProduct: saved)
            return try .rendered(
                "Saved one-time product \(productId) for \(packageName) (fields: \(mask)). \(appliedImmediately)\n"
                    + summary(of: saved),
                structured: output)
        },

        ToolSpec(
            name: "play_manage_purchase_options",
            description: """
                Activate, deactivate, or delete purchase options of one one-time product. Takes effect \
                immediately (not edit-scoped, no commit). Google refuses to delete a purchase option that \
                has offers unless force is true, which deletes those offers too. delete needs confirmDelete. \
                To create or change a purchase option, update the product's purchaseOptions with \
                play_manage_one_time_product.
                """,
            arguments: [
                packageArgument,
                actionArgument(["activate", "deactivate", "delete"], "What to do."),
                .string("productId", "One-time product id, e.g. coins_100.", required: true),
                .stringArray(
                    "purchaseOptionIds", "Purchase option ids (1-\(GooglePlayClient.monetizationBatchLimit)), e.g. [\"buy\"].",
                    required: true),
                .boolean("force", "For delete: also delete the offers under each purchase option."),
                latencyToleranceArgument,
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["activate", "deactivate", "delete"])
            let productId = try arguments.require("productId")
            guard let optionIds = try arguments.stringList("purchaseOptionIds") else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'purchaseOptionIds'.")
            }
            try validateCatalogIds(optionIds, name: "purchaseOptionId")
            let tolerance = try latencyTolerance(arguments)
            var output = ToolOutput.CatalogWrite(
                packageName: packageName, resource: "purchaseOptions", action: action, ids: ["productId": productId],
                affectedIds: optionIds)
            let list = optionIds.joined(separator: ", ")
            if action == "delete" {
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["productId", "purchaseOptionIds", "force", "latencyTolerance", "confirmDelete"])
                let force = try arguments.bool("force")
                let offers = force == true ? " and every offer under them" : ""
                try requireConfirmation(
                    arguments, "confirmDelete",
                    "This permanently deletes purchase options \(list) of one-time product '\(productId)' (\(packageName))\(offers).")
                try await client().deletePurchaseOptions(
                    packageName: packageName, productId: productId, purchaseOptionIds: optionIds, force: force,
                    latencyTolerance: tolerance)
                return try .rendered(
                    "Deleted purchase options \(list) of \(productId) (\(packageName))\(offers). \(appliedImmediately)",
                    structured: output)
            }
            try rejectUnused(arguments, action: action, allowed: ["productId", "purchaseOptionIds", "latencyTolerance"])
            let products = try await client().updatePurchaseOptionStates(
                packageName: packageName, productId: productId, purchaseOptionIds: optionIds, activate: action == "activate",
                latencyTolerance: tolerance)
            output.oneTimeProduct = products.last
            let states = (products.last?.purchaseOptions ?? []).filter { optionIds.contains($0.purchaseOptionId ?? "") }
                .map { "\($0.purchaseOptionId ?? "?") \($0.state ?? "unknown")" }
            return try .rendered(
                "\(action == "activate" ? "Activated" : "Deactivated") purchase options \(list) of \(productId) "
                    + "(\(packageName)); states now: \(states.isEmpty ? "not returned" : states.joined(separator: ", ")). "
                    + appliedImmediately,
                structured: output)
        },

        ToolSpec(
            name: "play_manage_one_time_product_offer",
            description: """
                Change offers on a one-time product's purchase option (discounts, pre-orders). Takes effect \
                immediately (not edit-scoped, no commit). update patches the fields in updateMask (default: \
                every top-level field body sets); with allowMissing true it creates the offer, as a draft. \
                activate and deactivate switch it on or off. cancel ends a pre-order offer and cancels its \
                pending orders; it needs confirmCancel. delete takes offerId or several offerIds and needs \
                confirmDelete.
                """,
            arguments: [
                packageArgument,
                actionArgument(["update", "activate", "deactivate", "cancel", "delete"], "What to do."),
                .string("productId", "One-time product id, e.g. coins_100.", required: true),
                .string("purchaseOptionId", "Purchase option id, e.g. buy.", required: true),
                .string("offerId", "Offer id, e.g. spring-sale. For delete, offerIds may name several instead."),
                .stringArray("offerIds", "For delete: several offer ids (1-\(GooglePlayClient.monetizationBatchLimit))."),
                .string(
                    "body",
                    """
                    For update: the OneTimeProductOffer as a JSON object, in Google's shape, e.g. \
                    {"discountedOffer":{"startTime":"2026-03-01T00:00:00Z","endTime":"2026-03-08T00:00:00Z"},\
                    "regionalPricingAndAvailabilityConfigs":[{"regionCode":"US","relativeDiscount":0.25,\
                    "availability":"AVAILABLE"}]}. packageName, productId, purchaseOptionId, and offerId are filled in; \
                    if given they must match.
                    """),
                regionsVersionArgument,
                updateMaskArgument,
                allowMissingArgument,
                latencyToleranceArgument,
                .boolean("confirmCancel", "Must be true for action cancel, once the user has agreed."),
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["update", "activate", "deactivate", "cancel", "delete"])
            let productId = try arguments.require("productId")
            let optionId = try arguments.require("purchaseOptionId")
            let parent = "purchase option '\(optionId)' of one-time product '\(productId)' (\(packageName))"
            let tolerance = try latencyTolerance(arguments)
            var ids = ["productId": productId, "purchaseOptionId": optionId]
            if action == "delete" {
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["productId", "purchaseOptionId", "offerId", "offerIds", "latencyTolerance", "confirmDelete"])
                let offerIds: [String]
                switch (try arguments.string("offerId"), try arguments.stringList("offerIds")) {
                case (let single?, nil): offerIds = [single]
                case (nil, let several?): offerIds = several
                case (.some, .some):
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass offerId or offerIds, not both.")
                case (nil, nil):
                    throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'offerId' (or offerIds).")
                }
                try validateCatalogIds(offerIds, name: "offerId")
                let list = offerIds.joined(separator: ", ")
                try requireConfirmation(arguments, "confirmDelete", "This permanently deletes offers \(list) of \(parent).")
                try await client().deleteOneTimeProductOffers(
                    packageName: packageName, productId: productId, purchaseOptionId: optionId, offerIds: offerIds,
                    latencyTolerance: tolerance)
                return try .rendered(
                    "Deleted offers \(list) of \(parent). \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "oneTimeProductOffer", action: action, ids: ids,
                        affectedIds: offerIds))
            }
            let offerId = try arguments.require("offerId")
            ids["offerId"] = offerId
            let name = "offer '\(offerId)' of \(parent)"
            let base = ["productId", "purchaseOptionId", "offerId", "latencyTolerance"]
            var output = ToolOutput.CatalogWrite(
                packageName: packageName, resource: "oneTimeProductOffer", action: action, ids: ids)
            let saved: GooglePlayOneTimeProductOffer
            let verb: String
            switch action {
            case "update":
                try rejectUnused(arguments, action: action, allowed: Set(base + ["body", "regionsVersion", "updateMask", "allowMissing"]))
                let body = try resourceBody(
                    arguments,
                    identifiers: [
                        ("packageName", packageName), ("productId", productId), ("purchaseOptionId", optionId),
                        ("offerId", offerId),
                    ])
                let mask = try updateMask(
                    arguments, body: body,
                    fixed: ["packageName", "productId", "purchaseOptionId", "offerId", "state", "regionsVersion"])
                let regionsVersion = try arguments.require("regionsVersion")
                saved = try await client().saveOneTimeProductOffer(
                    packageName: packageName, productId: productId, purchaseOptionId: optionId,
                    offer: GooglePlayOneTimeProductOffer(json: body), updateMask: mask, regionsVersion: regionsVersion,
                    allowMissing: try arguments.bool("allowMissing"), latencyTolerance: tolerance)
                output.updateMask = mask
                output.regionsVersion = regionsVersion
                verb = "Saved (fields: \(mask))"
            case "cancel":
                try rejectUnused(arguments, action: action, allowed: Set(base + ["confirmCancel"]))
                try requireConfirmation(
                    arguments, "confirmCancel",
                    "This cancels \(name): it ends the offer for good, and Google cancels every pending order for it.")
                saved = try await client().cancelOneTimeProductOffer(
                    packageName: packageName, productId: productId, purchaseOptionId: optionId, offerId: offerId,
                    latencyTolerance: tolerance)
                verb = "Cancelled"
            default:
                try rejectUnused(arguments, action: action, allowed: Set(base))
                let play = try client()
                saved =
                    action == "activate"
                    ? try await play.activateOneTimeProductOffer(
                        packageName: packageName, productId: productId, purchaseOptionId: optionId, offerId: offerId,
                        latencyTolerance: tolerance)
                    : try await play.deactivateOneTimeProductOffer(
                        packageName: packageName, productId: productId, purchaseOptionId: optionId, offerId: offerId,
                        latencyTolerance: tolerance)
                verb = action == "activate" ? "Activated" : "Deactivated"
            }
            output.oneTimeProductOffer = saved
            return try .rendered(
                "\(verb) \(name); its state is now \(saved.state ?? "unknown"). \(appliedImmediately)", structured: output)
        },

        ToolSpec(
            name: "play_manage_in_app_product",
            description: """
                Create, change, or delete a managed product through Google's OLDER in-app products API \
                (inappproducts). Takes effect immediately (not edit-scoped, no commit). insert creates; \
                patch changes the fields body sets; update replaces the whole product (allowMissing creates \
                it). delete needs confirmDelete. Prefer play_manage_one_time_product: products converted to \
                the newer model can only be managed there, this API no longer handles subscriptions, and \
                Google may have switched it off for the app (a 403 asking to migrate to the new publishing \
                API), in which case use play_manage_one_time_product instead.
                """,
            arguments: [
                packageArgument,
                actionArgument(["insert", "patch", "update", "delete"], "What to do."),
                .string("sku", "Product SKU, e.g. coins_100.", required: true),
                .string(
                    "body",
                    """
                    For insert, patch, and update: the InAppProduct as a JSON object, in Google's shape, e.g. \
                    {"status":"active","purchaseType":"managedUser","defaultLanguage":"en-US",\
                    "defaultPrice":{"priceMicros":"990000","currency":"USD"},\
                    "listings":{"en-US":{"title":"100 coins","description":"A bag of coins"}}}. sku and packageName \
                    are filled in; if given they must match.
                    """),
                .boolean("autoConvertMissingPrices", "Fill every region without a price from the default price."),
                .boolean("allowMissing", "For update: create the product if it does not exist."),
                latencyToleranceArgument,
                confirmDeleteArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["insert", "patch", "update", "delete"])
            let sku = try arguments.require("sku")
            let ids = ["sku": sku]
            if action == "delete" {
                try rejectUnused(arguments, action: action, allowed: ["sku", "latencyTolerance", "confirmDelete"])
                let tolerance = try latencyTolerance(arguments)
                try requireConfirmation(
                    arguments, "confirmDelete", "This permanently deletes in-app product '\(sku)' of \(packageName).")
                let play = try client()
                let outcome = try await deleteOutcome {
                    try await withLegacyInAppProductsGuidance {
                        try await play.deleteInAppProduct(packageName: packageName, sku: sku, latencyTolerance: tolerance)
                    }
                }
                let text = deletionText(
                    outcome, confirmed: "Deleted in-app product \(sku) of \(packageName).",
                    subject: "In-app product \(sku) of \(packageName)")
                return try .rendered(
                    "\(text) \(appliedImmediately)",
                    structured: ToolOutput.CatalogWrite(
                        packageName: packageName, resource: "inAppProduct", action: action, ids: ids, deleteOutcome: outcome))
            }
            let allowed: Set<String> =
                switch action {
                case "insert": ["sku", "body", "autoConvertMissingPrices"]
                case "patch": ["sku", "body", "autoConvertMissingPrices", "latencyTolerance"]
                default: ["sku", "body", "autoConvertMissingPrices", "latencyTolerance", "allowMissing"]
                }
            try rejectUnused(arguments, action: action, allowed: allowed)
            let product = GooglePlayInAppProduct(
                json: try resourceBody(arguments, identifiers: [("packageName", packageName), ("sku", sku)]))
            let autoConvert = try arguments.bool("autoConvertMissingPrices")
            let tolerance = try latencyTolerance(arguments)
            let allowMissing = try arguments.bool("allowMissing")
            let play = try client()
            let saved: GooglePlayInAppProduct = try await withLegacyInAppProductsGuidance {
                switch action {
                case "insert":
                    try await play.insertInAppProduct(
                        packageName: packageName, product: product, autoConvertMissingPrices: autoConvert)
                case "patch":
                    try await play.patchInAppProduct(
                        packageName: packageName, sku: sku, product: product, autoConvertMissingPrices: autoConvert,
                        latencyTolerance: tolerance)
                default:
                    try await play.updateInAppProduct(
                        packageName: packageName, sku: sku, product: product, allowMissing: allowMissing,
                        autoConvertMissingPrices: autoConvert, latencyTolerance: tolerance)
                }
            }
            let summary = render(
                inAppProducts: ToolOutput.InAppProducts(
                    packageName: packageName, api: "inappproducts", inAppProducts: [saved], nextPageToken: nil))
            let verb = ["insert": "Created", "patch": "Patched"][action] ?? "Replaced"
            return try .rendered(
                "\(verb) in-app product \(sku) of \(packageName) (older inappproducts API). \(appliedImmediately)\n\(summary)",
                structured: ToolOutput.CatalogWrite(
                    packageName: packageName, resource: "inAppProduct", action: action, ids: ids, inAppProduct: saved))
        },
    ]

    // MARK: - Argument helpers

    static func requiredAction(_ arguments: ToolArguments, _ actions: [String]) throws -> String {
        guard let action = try arguments.choice("action", from: actions) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Missing required argument 'action'. Expected one of: \(actions.joined(separator: ", ")).")
        }
        return action
    }

    /// Fails when the call supplied an argument the action does not use, so a value meant for a
    /// different action is never silently dropped.
    static func rejectUnused(_ arguments: ToolArguments, action: String, allowed: Set<String>) throws {
        let unused = arguments.suppliedKeys.subtracting(allowed).subtracting(commonWriteArguments)
        guard unused.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Action \(action) does not take \(unused.sorted().joined(separator: ", ")); remove it.")
        }
    }

    /// Fails with `message` unless the boolean argument `key` is true.
    static func requireConfirmation(_ arguments: ToolArguments, _ key: String, _ message: String) throws {
        guard try arguments.bool(key) == true else {
            throw GoogleAPIError.invalidConfiguration(reason: "Refused: \(message) Pass \(key): true once the user has agreed.")
        }
    }

    static func latencyTolerance(_ arguments: ToolArguments) throws -> GooglePlayLatencyTolerance? {
        try arguments.choice("latencyTolerance", from: latencyToleranceNames).flatMap(GooglePlayLatencyTolerance.init(rawValue:))
    }

    /// The `body` argument as one JSON object, with each identifier checked against the path
    /// argument of the same name: one the body leaves out is filled in, one it sets differently
    /// fails the call.
    static func resourceBody(
        _ arguments: ToolArguments, identifiers: [(String, String)]
    ) throws -> [String: GooglePlayJSON] {
        var object = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
        for (key, expected) in identifiers {
            switch object[key] {
            case nil, .null?:
                object[key] = .string(expected)
            case .string(let value)? where value == expected:
                break
            case .string(let value)?:
                throw GoogleAPIError.invalidConfiguration(
                    reason: "body.\(key) is '\(value)' but the \(key) argument is '\(expected)'; they must match.")
            default:
                throw GoogleAPIError.invalidConfiguration(reason: "body.\(key) must be a string.")
            }
        }
        return object
    }

    /// The characters an update mask may hold: field paths separated by commas.
    private static let updateMaskAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.,")

    /// The `updateMask` argument, or every top-level field `body` sets other than `fixed` ones
    /// (identifiers and output-only fields).
    static func updateMask(
        _ arguments: ToolArguments, body: [String: GooglePlayJSON], fixed: Set<String>
    ) throws -> String {
        if let mask = try arguments.string("updateMask") {
            let fields = mask.split(separator: ",", omittingEmptySubsequences: false)
            guard mask.unicodeScalars.allSatisfy(updateMaskAllowed.contains), fields.allSatisfy({ !$0.isEmpty }) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "updateMask '\(mask)' must be comma-separated field names, e.g. listings,basePlans.")
            }
            return mask
        }
        let fields = body.keys.filter { !fixed.contains($0) }.sorted()
        guard !fields.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body sets no field to change besides identifiers; add the fields to update, or pass updateMask.")
        }
        return fields.joined(separator: ",")
    }

    /// The regional price migrations in a `migratePrices` body, checked field by field.
    static func priceMigrations(
        _ arguments: ToolArguments, packageName: String, productId: String, basePlanId: String
    ) throws -> [GooglePlayRegionalPriceMigration] {
        let body = try resourceBody(
            arguments, identifiers: [("packageName", packageName), ("productId", productId), ("basePlanId", basePlanId)])
        let unknown = Set(body.keys).subtracting(["packageName", "productId", "basePlanId", "regionalPriceMigrations"])
        guard unknown.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    body has unknown field(s) \(unknown.sorted().joined(separator: ", ")); pass regionsVersion and \
                    latencyTolerance as arguments, and the regions in regionalPriceMigrations.
                    """
            )
        }
        guard let entries = body["regionalPriceMigrations"]?.arrayValue, !entries.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body must hold a non-empty regionalPriceMigrations array, e.g. "
                    + #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z"}]}."#)
        }
        let allowedKeys: Set<String> = ["regionCode", "oldestAllowedPriceVersionTime", "priceIncreaseType"]
        var seen: Set<String> = []
        return try entries.enumerated().map { index, entry in
            let label = "body regionalPriceMigrations[\(index)]"
            guard let object = entry.objectValue else {
                throw GoogleAPIError.invalidConfiguration(reason: "\(label) is not a JSON object.")
            }
            let extra = Set(object.keys).subtracting(allowedKeys)
            guard extra.isEmpty else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "\(label) has unknown field(s) \(extra.sorted().joined(separator: ", ")).")
            }
            guard let region = object["regionCode"]?.stringValue, region.count == 2,
                region.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) })
            else {
                throw GoogleAPIError.invalidConfiguration(reason: "\(label).regionCode must be a two-letter code such as US.")
            }
            guard seen.insert(region).inserted else {
                throw GoogleAPIError.invalidConfiguration(reason: "Region \(region) appears more than once.")
            }
            guard let time = object["oldestAllowedPriceVersionTime"]?.stringValue, isRFC3339(time) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "\(label).oldestAllowedPriceVersionTime must be an RFC 3339 time such as 2026-01-01T00:00:00Z.")
            }
            let increase = object["priceIncreaseType"]?.stringValue
            if let increase, !GooglePlayRegionalPriceMigration.priceIncreaseTypes.contains(increase) {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "\(label).priceIncreaseType must be one of "
                        + "\(GooglePlayRegionalPriceMigration.priceIncreaseTypes.joined(separator: ", ")).")
            }
            return GooglePlayRegionalPriceMigration(
                regionCode: region, oldestAllowedPriceVersionTime: time, priceIncreaseType: increase)
        }
    }

    /// Whether `value` parses as an RFC 3339 time, with or without fractional seconds.
    static func isRFC3339(_ value: String) -> Bool {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: value) != nil || fractional.date(from: value) != nil
    }

    // MARK: - Summaries

    static func summary(of subscription: GooglePlaySubscription) -> String {
        render(
            subscriptions: ToolOutput.Subscriptions(
                packageName: subscription.packageName ?? "", subscriptions: [subscription], nextPageToken: nil,
                offerCounts: nil, offerCountsComplete: nil),
            detailed: false, countsRequested: false
        )
        .split(separator: "\n").dropFirst().joined(separator: "\n")
    }

    static func summary(of product: GooglePlayOneTimeProduct) -> String {
        render(
            oneTimeProducts: ToolOutput.OneTimeProducts(
                packageName: product.packageName ?? "", oneTimeProducts: [product], nextPageToken: nil),
            detailed: false
        )
        .split(separator: "\n").dropFirst().joined(separator: "\n")
    }
}
