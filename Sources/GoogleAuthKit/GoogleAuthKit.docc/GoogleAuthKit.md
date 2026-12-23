# ``GoogleAuthKit``

Google service-account credentials, RS256 JWT → OAuth2 token exchange, and GitHub Actions
Workload Identity Federation.

## Overview

GoogleAuthKit turns a Google Cloud identity into a short-lived bearer token for any Google API.
It is scope-agnostic: the same types back the Play Developer API (``GoogleServiceAccountJWTGenerator/Scope/androidPublisher``),
the Play Developer Reporting API (``GoogleServiceAccountJWTGenerator/Scope/playDeveloperReporting``),
Firebase App Distribution (``GoogleServiceAccountJWTGenerator/Scope/cloudPlatform``), or any
scope you construct.

It depends on Foundation, `swift-crypto`, and `swift-log`. Nothing shells out, so it runs unchanged on
macOS and Linux.

```swift
import GoogleAuthKit

let credentials = try GoogleServiceAccountCredentials(jsonPath: "./service-account.json")
let generator = GoogleServiceAccountJWTGenerator(credentials: credentials, scope: .androidPublisher)
let token = try await generator.cachedOrNewToken()
```

Both token sources cache the access token and reuse it until it is within a minute of expiry, so
keep one instance alive rather than creating one per request.

### Choosing a credential source

| Where the code runs | Use |
|---|---|
| A developer machine, a server, or CI with a key secret | ``GoogleServiceAccountCredentials`` + ``GoogleServiceAccountJWTGenerator`` |
| GitHub Actions without a stored key, especially where key creation is blocked by org policy (`cloud-platform` by default, or `androidPublisher` for Play) | ``WorkloadIdentityFederationClient`` |

See <doc:WorkloadIdentityFederation> for the keyless setup.

### Errors

Every Google failure conforms to ``GoogleServiceError``, so a consumer needs one mapping into its own
error domain. ``GoogleServiceError/googleAPIError`` is the ``GoogleAPIError`` at the root of a
failure. Its `apiError` case unwraps Google's `{"error":{"message":…,"status":…}}` envelope, so
messages stay readable. Cases may be added, so end a `switch` over it with `@unknown default`.

## Topics

### Service-account keys

- ``GoogleServiceAccountCredentials``
- ``GoogleServiceAccountJWTGenerator``
- ``GoogleOAuth2TokenResponse``

### Keyless authentication

- <doc:WorkloadIdentityFederation>
- ``WorkloadIdentityFederationClient``

### Errors

- ``GoogleServiceError``
- ``GoogleAPIError``
