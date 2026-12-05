import Foundation
import GoogleAuthKit

// MARK: - Users and grants

/// A permission that applies across a whole developer account (`User.developerAccountPermissions`).
///
/// Google's `DEVELOPER_LEVEL_PERMISSION_UNSPECIFIED` is not a case: it cannot be granted. A user
/// read back from Google keeps its permissions as strings (``GooglePlayUser/developerAccountPermissions``),
/// so a permission Google adds later still decodes.
public enum GooglePlayDeveloperAccountPermission: String, Codable, Sendable, CaseIterable {
    case canSeeAllApps = "CAN_SEE_ALL_APPS"
    case canViewFinancialDataGlobal = "CAN_VIEW_FINANCIAL_DATA_GLOBAL"
    case canManagePermissionsGlobal = "CAN_MANAGE_PERMISSIONS_GLOBAL"
    case canEditGamesGlobal = "CAN_EDIT_GAMES_GLOBAL"
    case canPublishGamesGlobal = "CAN_PUBLISH_GAMES_GLOBAL"
    case canReplyToReviewsGlobal = "CAN_REPLY_TO_REVIEWS_GLOBAL"
    case canManagePublicApksGlobal = "CAN_MANAGE_PUBLIC_APKS_GLOBAL"
    case canManageTrackApksGlobal = "CAN_MANAGE_TRACK_APKS_GLOBAL"
    case canManageTrackUsersGlobal = "CAN_MANAGE_TRACK_USERS_GLOBAL"
    case canManagePublicListingGlobal = "CAN_MANAGE_PUBLIC_LISTING_GLOBAL"
    case canManageDraftAppsGlobal = "CAN_MANAGE_DRAFT_APPS_GLOBAL"
    case canCreateManagedPlayAppsGlobal = "CAN_CREATE_MANAGED_PLAY_APPS_GLOBAL"
    case canChangeManagedPlaySettingGlobal = "CAN_CHANGE_MANAGED_PLAY_SETTING_GLOBAL"
    case canManageOrdersGlobal = "CAN_MANAGE_ORDERS_GLOBAL"
    case canManageAppContentGlobal = "CAN_MANAGE_APP_CONTENT_GLOBAL"
    case canViewNonFinancialDataGlobal = "CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL"
    case canViewAppQualityGlobal = "CAN_VIEW_APP_QUALITY_GLOBAL"
    case canManageDeeplinksGlobal = "CAN_MANAGE_DEEPLINKS_GLOBAL"
    case canViewConnectedAppsGlobal = "CAN_VIEW_CONNECTED_APPS_GLOBAL"
    case canEditConnectedAppsGlobal = "CAN_EDIT_CONNECTED_APPS_GLOBAL"

    /// Whether Google's discovery document marks the permission deprecated.
    public var isDeprecated: Bool {
        self == .canSeeAllApps || self == .canChangeManagedPlaySettingGlobal
    }

    /// The permissions that may still be granted: every case but the deprecated ones.
    public static let grantable = allCases.filter { !$0.isDeprecated }

    /// Google's description of the permission.
    public var summary: String {
        switch self {
        case .canSeeAllApps: "View app information and download bulk reports (read-only); deprecated"
        case .canViewFinancialDataGlobal: "View financial data, orders, and cancellation survey responses"
        case .canManagePermissionsGlobal: "Admin (all permissions)"
        case .canEditGamesGlobal: "Edit Play Games Services projects"
        case .canPublishGamesGlobal: "Publish Play Games Services projects"
        case .canReplyToReviewsGlobal: "Reply to reviews"
        case .canManagePublicApksGlobal: "Release to production, exclude devices, and use app signing by Google Play"
        case .canManageTrackApksGlobal: "Release to testing tracks"
        case .canManageTrackUsersGlobal: "Manage testing tracks and edit tester lists"
        case .canManagePublicListingGlobal: "Manage store presence"
        case .canManageDraftAppsGlobal: "Create, edit, and delete draft apps"
        case .canCreateManagedPlayAppsGlobal: "Create and publish private apps to your organization"
        case .canChangeManagedPlaySettingGlobal: "Choose whether apps are public or private; deprecated and no longer supported"
        case .canManageOrdersGlobal: "Manage orders and subscriptions"
        case .canManageAppContentGlobal: "Manage policy related pages on all apps"
        case .canViewNonFinancialDataGlobal: "View app information and download bulk reports (read-only)"
        case .canViewAppQualityGlobal: "View app quality information for all apps"
        case .canManageDeeplinksGlobal: "Manage the deep links setup for all apps"
        case .canViewConnectedAppsGlobal: "View connected apps"
        case .canEditConnectedAppsGlobal: "Edit connected apps"
        }
    }
}

/// A permission on one app (`Grant.appLevelPermissions`).
///
/// Google's `APP_LEVEL_PERMISSION_UNSPECIFIED` is not a case: it cannot be granted.
public enum GooglePlayAppLevelPermission: String, Codable, Sendable, CaseIterable {
    case canAccessApp = "CAN_ACCESS_APP"
    case canViewFinancialData = "CAN_VIEW_FINANCIAL_DATA"
    case canManagePermissions = "CAN_MANAGE_PERMISSIONS"
    case canReplyToReviews = "CAN_REPLY_TO_REVIEWS"
    case canManagePublicApks = "CAN_MANAGE_PUBLIC_APKS"
    case canManageTrackApks = "CAN_MANAGE_TRACK_APKS"
    case canManageTrackUsers = "CAN_MANAGE_TRACK_USERS"
    case canManagePublicListing = "CAN_MANAGE_PUBLIC_LISTING"
    case canManageDraftApps = "CAN_MANAGE_DRAFT_APPS"
    case canManageOrders = "CAN_MANAGE_ORDERS"
    case canManageAppContent = "CAN_MANAGE_APP_CONTENT"
    case canViewNonFinancialData = "CAN_VIEW_NON_FINANCIAL_DATA"
    case canViewAppQuality = "CAN_VIEW_APP_QUALITY"
    case canManageDeeplinks = "CAN_MANAGE_DEEPLINKS"

    /// Whether Google's discovery document marks the permission deprecated.
    public var isDeprecated: Bool { self == .canAccessApp }

    /// The permissions that may still be granted: every case but the deprecated one.
    public static let grantable = allCases.filter { !$0.isDeprecated }

    /// Google's description of the permission.
    public var summary: String {
        switch self {
        case .canAccessApp: "View app information (read-only); deprecated"
        case .canViewFinancialData: "View financial data"
        case .canManagePermissions: "Admin (all permissions) on this app"
        case .canReplyToReviews: "Reply to reviews"
        case .canManagePublicApks: "Release to production, exclude devices, and use app signing by Google Play"
        case .canManageTrackApks: "Release to testing tracks"
        case .canManageTrackUsers: "Manage testing tracks and edit tester lists"
        case .canManagePublicListing: "Manage store presence"
        case .canManageDraftApps: "Edit and delete draft apps"
        case .canManageOrders: "Manage orders and subscriptions"
        case .canManageAppContent: "Manage policy related pages"
        case .canViewNonFinancialData: "View app information (read-only)"
        case .canViewAppQuality: "View app quality data such as vitals and crashes"
        case .canManageDeeplinks: "Manage the deep links setup"
        }
    }
}

/// One app's permissions for a user (Google's `Grant`).
public struct GooglePlayGrant: Codable, Sendable, Equatable {
    /// `developers/{developer}/users/{email}/grants/{packageName}`; a draft app's id stands in
    /// for the package name.
    public var name: String?
    /// The app's package name; empty for a draft app.
    public var packageName: String?
    /// The permissions on this app, as Google sends them, such as `CAN_REPLY_TO_REVIEWS`.
    public var appLevelPermissions: [String]?

    public init(name: String? = nil, packageName: String? = nil, appLevelPermissions: [String]? = nil) {
        self.name = name
        self.packageName = packageName
        self.appLevelPermissions = appLevelPermissions
    }
}

/// A user with access to a developer account (Google's `User`).
public struct GooglePlayUser: Codable, Sendable, Equatable {
    /// `developers/{developer}/users/{email}`.
    public var name: String?
    public var email: String?
    /// `INVITED`, `INVITATION_EXPIRED`, `ACCESS_GRANTED`, or `ACCESS_EXPIRED`.
    public var accessState: String?
    /// When the user's access expires (RFC 3339), if it does.
    public var expirationTime: String?
    /// Account-wide permissions, as Google sends them, such as `CAN_VIEW_FINANCIAL_DATA_GLOBAL`.
    public var developerAccountPermissions: [String]?
    /// Per-app permissions.
    public var grants: [GooglePlayGrant]?
    /// True when the user holds permissions the caller cannot see or manage, or is the account
    /// owner: such a user cannot be fully managed through the API.
    public var partial: Bool?

    public init(
        name: String? = nil, email: String? = nil, accessState: String? = nil, expirationTime: String? = nil,
        developerAccountPermissions: [String]? = nil, grants: [GooglePlayGrant]? = nil, partial: Bool? = nil
    ) {
        self.name = name
        self.email = email
        self.accessState = accessState
        self.expirationTime = expirationTime
        self.developerAccountPermissions = developerAccountPermissions
        self.grants = grants
        self.partial = partial
    }
}

/// How a user update changes the expiry of their access.
public enum GooglePlayUserExpiration: Sendable, Equatable {
    /// Access expires at this RFC 3339 time, which Google requires to be in the future.
    case at(String)
    /// Access no longer expires.
    case never
}

// MARK: - App signing with a self-hosted Cloud KMS key

/// A private key held in the developer's own Google Cloud KMS (Google's `CloudKmsKey`).
public struct GooglePlayCloudKmsKey: Codable, Sendable, Equatable {
    /// `projects/{project}/locations/{location}/keyRings/{ring}/cryptoKeys/{key}/cryptoKeyVersions/{version}`.
    /// Google Play's service account needs Decrypt and Sign permissions on it.
    public var cryptoKeyVersionResource: String

    public init(cryptoKeyVersionResource: String) {
        self.cryptoKeyVersionResource = cryptoKeyVersionResource
    }
}

/// A Cloud KMS key and its certificate (Google's `CloudKmsKeyAndCert`).
public struct GooglePlayCloudKmsKeyAndCert: Codable, Sendable, Equatable {
    public var cloudKmsKey: GooglePlayCloudKmsKey
    /// The key's certificate as PEM text; sent base64-encoded, as Google's `bytes` fields are.
    public var pemCertificate: Data

    public init(cloudKmsKey: GooglePlayCloudKmsKey, pemCertificate: Data) {
        self.cloudKmsKey = cloudKmsKey
        self.pemCertificate = pemCertificate
    }
}

/// Google's `EnrollAppRequest`: enrolls an app in Play App Signing with a self-hosted Cloud KMS
/// key. Set exactly one of ``enrollExistingApp`` and ``enrollNewApp``.
public struct GooglePlayEnrollAppRequest: Codable, Sendable, Equatable {
    public struct ExistingApp: Codable, Sendable, Equatable {
        public var cloudKmsKey: GooglePlayCloudKmsKey

        public init(cloudKmsKey: GooglePlayCloudKmsKey) {
            self.cloudKmsKey = cloudKmsKey
        }
    }

    public struct NewApp: Codable, Sendable, Equatable {
        public var cloudKmsKeyAndCert: GooglePlayCloudKmsKeyAndCert

        public init(cloudKmsKeyAndCert: GooglePlayCloudKmsKeyAndCert) {
            self.cloudKmsKeyAndCert = cloudKmsKeyAndCert
        }
    }

    /// Enrolls an app that already exists; the key then signs it.
    public var enrollExistingApp: ExistingApp?
    /// Changes the signing key of an app that has never published to open testing or production.
    public var enrollNewApp: NewApp?
    /// The upload key's certificate as PEM text, if the app should get one.
    public var pemUploadCertificate: Data?

    public init(enrollExistingApp: ExistingApp? = nil, enrollNewApp: NewApp? = nil, pemUploadCertificate: Data? = nil) {
        self.enrollExistingApp = enrollExistingApp
        self.enrollNewApp = enrollNewApp
        self.pemUploadCertificate = pemUploadCertificate
    }
}

/// Why an app signing key is rotated (`RotateAppSigningKeyRequest.keyRotationReason`).
///
/// Google's `KEY_ROTATION_REASON_UNSPECIFIED` "cannot be used", so it is not a case.
public enum GooglePlayKeyRotationReason: String, Codable, Sendable, CaseIterable {
    case compromisedKey = "COMPROMISED_KEY"
    case useStrongerKey = "USE_STRONGER_KEY"
    case useSameKeyForMultipleApps = "USE_SAME_KEY_FOR_MULTIPLE_APPS"
    case routineKeyUpgrade = "ROUTINE_KEY_UPGRADE"
    case other = "OTHER"
}

/// Google's `RotateAppSigningKeyRequest`.
public struct GooglePlayRotateAppSigningKeyRequest: Codable, Sendable, Equatable {
    /// Google's `RotatedCloudKmsKey`: the new key and the proof of rotation.
    public struct RotatedKey: Codable, Sendable, Equatable {
        public var cloudKmsKeyAndCert: GooglePlayCloudKmsKeyAndCert
        /// The signing certificate lineage (proof of rotation) `apksigner rotate` writes.
        public var signingCertificateLineage: Data

        public init(cloudKmsKeyAndCert: GooglePlayCloudKmsKeyAndCert, signingCertificateLineage: Data) {
            self.cloudKmsKeyAndCert = cloudKmsKeyAndCert
            self.signingCertificateLineage = signingCertificateLineage
        }
    }

    public var rotatedCloudKmsKey: RotatedKey
    public var keyRotationReason: GooglePlayKeyRotationReason

    public init(rotatedCloudKmsKey: RotatedKey, keyRotationReason: GooglePlayKeyRotationReason) {
        self.rotatedCloudKmsKey = rotatedCloudKmsKey
        self.keyRotationReason = keyRotationReason
    }
}

/// Hex-encoded digests of a certificate (Google's `CertificateHashes`).
public struct GooglePlayCertificateHashes: Codable, Sendable, Equatable {
    public var certificateHashMd5: String?
    public var certificateHashSha1: String?
    public var certificateHashSha256: String?

    public init(certificateHashMd5: String? = nil, certificateHashSha1: String? = nil, certificateHashSha256: String? = nil) {
        self.certificateHashMd5 = certificateHashMd5
        self.certificateHashSha1 = certificateHashSha1
        self.certificateHashSha256 = certificateHashSha256
    }
}

/// Google's `EnrollAppResponse`.
public struct GooglePlayEnrollAppResponse: Codable, Sendable, Equatable {
    /// The app signing certificate. Google always sets it.
    public var signingCertificate: GooglePlayCertificateHashes?
    /// The upload certificate, when the request carried one.
    public var uploadCertificate: GooglePlayCertificateHashes?

    public init(signingCertificate: GooglePlayCertificateHashes? = nil, uploadCertificate: GooglePlayCertificateHashes? = nil) {
        self.signingCertificate = signingCertificate
        self.uploadCertificate = uploadCertificate
    }
}

/// Google's `RotateAppSigningKeyResponse`.
public struct GooglePlayRotateAppSigningKeyResponse: Codable, Sendable, Equatable {
    /// The new key's certificate. Google always sets it.
    public var rotatedKeyCertificate: GooglePlayCertificateHashes?

    public init(rotatedKeyCertificate: GooglePlayCertificateHashes? = nil) {
        self.rotatedKeyCertificate = rotatedKeyCertificate
    }
}
