import MCP

enum ToolOutputSchema {
    private enum Field {
        case string, integer, number, boolean, object, objects, strings

        var schema: Value {
            switch self {
            case .string: ["type": "string"]
            case .integer: ["type": "integer"]
            case .number: ["type": "number"]
            case .boolean: ["type": "boolean"]
            case .object: ["type": "object"]
            case .objects: ["type": "array", "items": ["type": "object"]]
            case .strings: ["type": "array", "items": ["type": "string"]]
            }
        }
    }

    private static func schema(_ required: [String: Field], optional: [String: Field] = [:]) -> Value {
        let fields = required.merging(optional) { first, _ in first }
        return [
            "type": "object",
            "properties": .object(fields.mapValues(\.schema)),
            "required": .array(required.keys.sorted().map(Value.string)),
        ]
    }

    static func output(for name: String) -> Value? {
        switch name {
        case "play_manage_user", "play_manage_user_grant":
            schema(
                ["developerId": .string, "resource": .string, "action": .string, "email": .string],
                optional: ["packageName": .string, "user": .object, "grant": .object, "deleteOutcome": .string])
        case "play_list_vitals_anomalies":
            schema(["packageName": .string, "anomalies": .objects], optional: ["filter": .string, "nextPageToken": .string])
        case "play_download_apk":
            schema(
                ["packageName": .string, "source": .string, "versionCode": .integer, "file": .object],
                optional: ["downloadId": .string, "variantId": .integer])
        case "play_list_apks":
            schema(["packageName": .string, "apks": .objects])
        case "play_update_app_details":
            schema(["packageName": .string, "editId": .string, "details": .object])
        case "play_list_app_recoveries":
            schema(["packageName": .string, "versionCode": .integer, "recoveryActions": .objects])
        case "play_manage_app_recovery":
            schema(["packageName": .string, "action": .string], optional: ["appRecoveryId": .string, "recoveryAction": .object])
        case "play_manage_app_signing":
            schema(
                ["packageName": .string, "action": .string, "cryptoKeyVersionResource": .string],
                optional: ["signingCertificate": .object, "uploadCertificate": .object, "rotatedKeyCertificate": .object])
        case "play_list_bundles":
            schema(["packageName": .string, "bundles": .objects])
        case "play_manage_subscription", "play_manage_base_plan", "play_manage_subscription_offer", "play_manage_one_time_product",
            "play_manage_purchase_options", "play_manage_one_time_product_offer", "play_manage_in_app_product":
            schema(
                ["packageName": .string, "resource": .string, "action": .string, "ids": .object],
                optional: [
                    "updateMask": .string, "regionsVersion": .string, "affectedIds": .strings, "subscription": .object,
                    "subscriptionOffer": .object, "oneTimeProduct": .object, "oneTimeProductOffer": .object, "inAppProduct": .object,
                    "regionalPriceMigrations": .objects, "deleteOutcome": .string,
                ])
        case "play_convert_region_prices":
            schema(
                ["packageName": .string, "price": .object, "convertedRegionPrices": .object],
                optional: ["productTaxCategoryCode": .string, "regionsVersion": .string, "convertedOtherRegionsPrice": .object])
        case "play_upload_data_safety_labels":
            schema(
                ["packageName": .string, "uploaded": .boolean, "verifiable": .boolean],
                optional: ["source": .string, "byteCount": .integer])
        case "play_upload_deobfuscation_file":
            schema(
                [
                    "packageName": .string, "editId": .string, "versionCode": .integer, "deobfuscationFileType": .string,
                    "fileName": .string, "byteCount": .integer,
                ], optional: ["deobfuscationFile": .object])
        case "play_create_device_tier_config":
            schema(["packageName": .string, "deviceTierConfig": .object])
        case "play_list_device_tier_configs":
            schema(["packageName": .string, "deviceTierConfigs": .objects], optional: ["nextPageToken": .string])
        case "play_list_error_issues":
            schema(
                ["packageName": .string, "startTime": .string, "endTime": .string, "orderBy": .string, "issues": .objects],
                optional: ["filter": .string, "nextPageToken": .string])
        case "play_list_error_reports":
            schema(
                [
                    "packageName": .string, "issueId": .string, "startTime": .string, "endTime": .string, "filter": .string,
                    "reports": .objects,
                ], optional: ["nextPageToken": .string])
        case "play_manage_expansion_file":
            schema(
                ["packageName": .string, "editId": .string, "action": .string, "apkVersionCode": .integer, "expansionFileType": .string],
                optional: ["expansionFile": .object, "fileName": .string, "byteCount": .integer])
        case "play_get_expansion_files":
            schema(["packageName": .string, "apkVersionCode": .integer, "files": .objects])
        case "play_get_external_transaction":
            schema(
                ["packageName": .string, "testPurchase": .boolean],
                optional: [
                    "externalTransactionId": .string, "transactionState": .string, "kind": .string, "transactionTime": .string,
                    "createTime": .string, "originalPreTaxAmount": .object, "originalTaxAmount": .object, "currentPreTaxAmount": .object,
                    "currentTaxAmount": .object, "initialExternalTransactionId": .string, "userRegionCode": .string,
                ])
        case "play_add_externally_hosted_apk":
            schema(
                ["packageName": .string, "editId": .string, "versionCode": .integer],
                optional: ["track": .string, "status": .string, "userFraction": .number, "externallyHostedApk": .object])
        case "play_list_generated_apks":
            schema(
                [
                    "packageName": .string, "versionCode": .integer, "certificateSha256Hashes": .strings, "apks": .objects,
                    "totalApks": .integer, "truncated": .boolean,
                ], optional: ["kind": .string])
        case "play_list_images":
            schema(["packageName": .string, "language": .string, "imageSets": .objects])
        case "play_delete_images":
            schema(
                [
                    "packageName": .string, "editId": .string, "language": .string, "imageType": .string, "allImages": .boolean,
                    "deletedImageIds": .strings,
                ], optional: ["deleted": .objects, "notFoundOnRetry": .strings])
        case "play_upload_images":
            schema([
                "packageName": .string, "editId": .string, "language": .string, "imageType": .string, "deleted": .objects,
                "uploaded": .objects,
            ])
        case "play_list_in_app_products":
            schema(["packageName": .string, "api": .string, "inAppProducts": .objects], optional: ["nextPageToken": .string])
        case "play_upload_internal_sharing_artifact":
            schema(["packageName": .string, "kind": .string, "fileName": .string, "byteCount": .integer, "artifact": .object])
        case "play_delete_listings":
            schema(
                ["packageName": .string, "editId": .string, "allLanguages": .boolean, "deletedLanguages": .strings],
                optional: ["notFoundOnRetry": .strings])
        case "play_update_listings":
            schema(["packageName": .string, "editId": .string, "changes": .objects])
        case "play_list_one_time_product_offers":
            schema(
                ["packageName": .string, "productId": .string, "purchaseOptionId": .string, "offers": .objects],
                optional: ["nextPageToken": .string])
        case "play_list_one_time_products":
            schema(["packageName": .string, "oneTimeProducts": .objects], optional: ["nextPageToken": .string])
        case "play_get_orders":
            schema(["packageName": .string, "orders": .objects])
        case "play_release_overview":
            schema(["packageName": .string, "tracks": .objects, "bundles": .objects, "apks": .objects])
        case "play_get_product_purchase":
            schema(
                ["packageName": .string, "api": .string, "testPurchase": .boolean],
                optional: [
                    "orderId": .string, "purchaseState": .string, "acknowledgementState": .string, "purchaseTime": .string,
                    "regionCode": .string, "purchaseType": .string, "productId": .string, "quantity": .integer,
                    "refundableQuantity": .integer, "consumptionState": .string, "lineItems": .objects,
                ])
        case "play_manage_order", "play_manage_product_purchase", "play_manage_subscription_purchase", "play_manage_subscriber_plan",
            "play_manage_external_transaction":
            schema(
                ["packageName": .string, "resource": .string, "action": .string, "ids": .object, "applied": .boolean],
                optional: ["deferral": .object, "planTransition": .object, "externalTransaction": .object])
        case "play_upload_and_release":
            schema(
                ["packageName": .string, "track": .string, "versionCode": .integer, "status": .string], optional: ["userFraction": .number])
        case "play_reply_to_review":
            schema(["packageName": .string, "reviewId": .string], optional: ["replyText": .string, "lastEdited": .object])
        case "play_list_reviews":
            schema(["packageName": .string, "reviews": .objects])
        case "play_promote_release", "play_update_rollout", "play_halt_rollout", "play_resume_rollout", "play_complete_rollout":
            schema(["packageName": .string, "track": .object])
        case "play_store_listing_overview":
            schema(
                ["packageName": .string, "details": .object, "listings": .objects], optional: ["language": .string, "imageCounts": .object])
        case "play_list_subscription_offers":
            schema(
                ["packageName": .string, "productId": .string, "basePlanId": .string, "offers": .objects],
                optional: ["nextPageToken": .string])
        case "play_get_subscription_purchase":
            schema(
                ["packageName": .string, "testPurchase": .boolean, "lineItems": .objects, "omittedFields": .strings],
                optional: [
                    "subscriptionState": .string, "acknowledgementState": .string, "startTime": .string, "regionCode": .string,
                    "etag": .string, "linkedPurchaseToken": .string, "autoResumeTime": .string, "pendingOrderId": .string,
                    "cancellation": .object,
                ])
        case "play_list_subscriptions":
            schema(
                ["packageName": .string, "subscriptions": .objects],
                optional: ["nextPageToken": .string, "offerCounts": .object, "offerCountsComplete": .boolean])
        case "play_create_system_apk_variant":
            schema(["packageName": .string, "versionCode": .integer, "variant": .object])
        case "play_list_system_apk_variants":
            schema(["packageName": .string, "versionCode": .integer, "variants": .objects])
        case "play_set_track_testers":
            schema(["packageName": .string, "editId": .string, "track": .string, "testers": .object])
        case "play_get_track_audience":
            schema(
                ["packageName": .string, "track": .string],
                optional: ["testers": .object, "countryAvailability": .object, "unavailable": .object])
        case "play_create_track":
            schema(["packageName": .string, "editId": .string, "formFactor": .string, "track": .object])
        case "play_list_track_releases":
            schema(["packageName": .string, "track": .string, "releases": .objects])
        case "play_list_tracks", "play_get_track":
            schema(["packageName": .string, "tracks": .objects])
        case "play_list_users":
            schema(["developerId": .string, "users": .objects], optional: ["nextPageToken": .string])
        case "play_validate_edit":
            schema(["packageName": .string, "editId": .string, "valid": .boolean])
        case "play_query_vitals_metric":
            schema(["packageName": .string, "days": .integer, "series": .object], optional: ["versionCode": .integer])
        case "play_vitals_overview":
            schema(
                ["packageName": .string, "days": .integer, "crashRate": .object, "anrRate": .object], optional: ["versionCode": .integer])
        case "play_list_voided_purchases":
            schema(["packageName": .string, "voidedPurchases": .objects], optional: ["nextPageToken": .string])
        default: nil
        }
    }
}
