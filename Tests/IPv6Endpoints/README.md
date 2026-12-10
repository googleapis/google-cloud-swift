# IPv6 endpoint tests

These tests verify that the real `AsyncHTTPClient.HTTPClient` wrapper in `GoogleGax` executes
requests over IPv6 loopback (`::1`) with RFC 3986 bracketed `Host` headers.

They live in the root package so they can share `CaptureServer` from `Sources/GoogleCloudTestHelpers`
instead of duplicating loopback server helpers and `NIOPosix` test dependencies in `swift-google-gax`.
