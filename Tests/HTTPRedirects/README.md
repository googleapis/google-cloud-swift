# HTTP redirect tests

These tests verify that the real `AsyncHTTPClient.HTTPClient` wrappers in `GoogleGax` and
`GoogleCloudStorage` disallow automatic HTTP `3xx` redirect following across origins and pass
`308 Resume Incomplete` responses carrying a `Location` header through to callers.

They live in the root package so they can share `CaptureServer` from `Sources/GoogleCloudTestHelpers`
instead of duplicating loopback server helpers and `NIOPosix` test dependencies across packages.
`GoogleAuth`'s redirect tests remain in `pkgs/swift-google-auth/Tests/Http/AuthHTTPClientTests.swift`
because `AuthHTTPClient` is internal to `GoogleAuth`.
