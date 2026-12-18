# How-To Guide: Generated Code Maintenance

This guide is intended for contributors to the `google-cloud-swift` SDK. It will
walk you through the steps necessary to generate a new library, offboard a
decommissioned library, update libraries with new changes in the proto
specifications, and refresh the generated code when the generator changes. For
instructions on bumping versions and publishing releases, see
[Creating Releases](howto-guide-releases.md).

## Prerequisites

Make sure your workstation has up-to-date versions of Swift and Go. Follow the
instructions in [Set Up Development Environment].

To install the generator dependencies use `librarian install`:

```bash
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
# Relatively slow, use `librarian -v` to get progress reports.
go run github.com/googleapis/librarian/cmd/librarian@${V} -v install
```

If you are generating Swift protobufs (e.g. `swift-protobuf` modules), you must
also install the `protoc` plugins for Swift. Follow the instructions in
[Installing Protobuf Compiler & Plugins].

## Onboard new library

In this example we will use `google/cloud/kms/v1`. Change the pattern as needed.

Create a new branch in your fork:

```bash
git checkout -b feat-google-cloud-kms-v1-generate-library
```

This command will generate the library, and format the code:

```bash
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
# add library to librarian.yaml
go run github.com/googleapis/librarian/cmd/librarian@${V} add google/cloud/kms/v1
# generate library
go run github.com/googleapis/librarian/cmd/librarian@${V} generate google-cloud-kms-v1
```

Commit all these changes and send a PR to merge them:

```bash
git add .
git commit -m "feat(kms/v1): generate library"
```

### Package traits for large libraries

For large APIs defining many independent services (such as Compute Engine or
Vertex AI), we enable Swift package traits (`per_service_traits: true`) in
`librarian.yaml` to reduce compile times and binary bloat. When traits are
enabled, configure `default_traits` for commonly used services. We enable
`per_service_traits` for large APIs, but the threshold is subject to change.
See [Architecture Guide](../../ARCHITECTURE.md#package-traits-for-large-apis)
for further details.

### Troubleshooting

See the [playbook](librarian-playbook.md).

## Offboard a library

When a Google Cloud service or API version is decommissioned, use
`librarian offboard` to mark the library as offboarded and replace it with a
minimal tombstone package. Keeping a tombstoned package in the repository
ensures `librarian generate --all` continues to work after the upstream protos
are removed from `googleapis`.

Before offboarding, check for references to the library, package directory, or
Swift module name in `librarian.yaml` (`default -> swift -> dependencies`),
`Package.swift`, `generated/*/Package.swift`, `ci/`, `pkgs/`, `guide/`,
`Tests/`, `Sources/`, and `.github/`. Resolve any active dependents first, and
remove any obsolete `default -> swift -> dependencies` or repository
references.

In this example we will use `google-cloud-beyondcorp-appconnections-v1`. Change
the pattern as needed (you can pass either a library name or an API path such
as `google/cloud/beyondcorp/appconnections/v1`):

```bash
git checkout -b chore-offboard-google-cloud-beyondcorp-appconnections-v1
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
# Mark the library as offboarded in librarian.yaml
go run github.com/googleapis/librarian/cmd/librarian@${V} offboard google-cloud-beyondcorp-appconnections-v1
# Replace the package with a minimal tombstone package
go run github.com/googleapis/librarian/cmd/librarian@${V} generate google-cloud-beyondcorp-appconnections-v1
```

- `librarian offboard` sets `offboarded: true` in `librarian.yaml`, removes
  obsolete API, generation, and skip (`skip_generate`, `skip_release`)
  configuration, preserves non-default `output` and Swift name overrides
  (`library_name_override`, `package_name_override`), and tidies
  `librarian.yaml`.
- `librarian generate` cleans `generated/swift-<library>` and writes a minimal,
  zero-dependency tombstone package (`.spi.yml`, `Package.swift`, `README.md`,
  `Sources/<ModuleName>/<ModuleName>.docc/Index.md`, and
  `Sources/<ModuleName>/PackageVersion.swift`) without reading upstream protos.
  It also formats the package with `swift-format` and excludes it from
  `generated/_libraries.json`.

Validate the changes, commit them, and open a PR:

```bash
env GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true swift build -Xswiftc -warnings-as-errors --package-path generated/swift-google-cloud-beyondcorp-appconnections-v1
swift-format lint --strict -r generated/swift-google-cloud-beyondcorp-appconnections-v1/Sources generated/swift-google-cloud-beyondcorp-appconnections-v1/Package.swift
./ci/lint.sh pr
go run github.com/googleapis/librarian/cmd/librarian@${V} generate --all
git add .
git commit -m "chore(beyondcorp-appconnections-v1): offboard library"
```

Leave `version` unchanged in `librarian.yaml` in the offboarding PR. On the
next release (see [Creating Releases](howto-guide-releases.md)),
`librarian bump --all` detects changes in the tombstoned package since the last
release tag and automatically applies a breaking bump (the next major version
for `>= 1.0.0`, or the next minor version for `0.x`), `librarian generate --all`
updates `PackageVersion.swift`, and `librarian publish` publishes the tombstone
once (unreleased libraries with no `version` set are skipped). Subsequent
releases skip the offboarded package automatically as long as its files do not
change.

## Update the code generation sources

Run:

```bash
git checkout -b chore-update-shas-circa-$(date +%Y-%m-%d)
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
go run github.com/googleapis/librarian/cmd/librarian@${V} update sources.discovery
go run github.com/googleapis/librarian/cmd/librarian@${V} update sources.googleapis
go run github.com/googleapis/librarian/cmd/librarian@${V} generate --all
go run github.com/googleapis/librarian/cmd/librarian@${V} tidy
```

Verify that any hand-written packages embedding generated code or
`idempotency_hook`s (such as `pkgs/swift-google-cloud-storage`) compile with the
updated generated code:

```bash
env GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true swift build --build-tests -Xswiftc -warnings-as-errors --package-path pkgs/swift-google-cloud-storage
```

If a hand-written library fails to compile because of a missing idempotency
hook (for example in `pkgs/swift-google-cloud-storage`):
- You can fix the problem in the same PR by implementing the missing hook (for
  example `resolveIdempotency(options:)` in
  `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/StorageIdempotency.swift`
  and tests in
  `pkgs/swift-google-cloud-storage/Tests/StorageIdempotencyTests.swift`,
  following `pkgs/swift-google-cloud-storage/AGENTS.md` or the package's
  idempotency conventions).
- Alternatively, add `skip_release: true` to that library's entry in
  `librarian.yaml` (such as `google-cloud-storage`), run `librarian tidy`, and
  create a GitHub tracking issue to fix the hooks in a separate PR.

Once validated, commit all changes and send a PR:

```bash
git add .
git commit -m"chore: update discovery and googleapis SHA circa $(date +%Y-%m-%d)" .
```

Then send a PR with whatever changed.

Alternatively you can run `librarian update --all` to update all sources at
once. Note that this includes `showcase` and `protojson-conformance`, though.

### Troubleshooting

See the [playbook](librarian-playbook.md).

## Update librarian

First get the latest version and update `librarian.yaml`:

```bash
git checkout -b chore-update-librarian-circa-$(date +%Y-%m-%d)
V=$(GOPROXY=direct go list -m -f '{{.Version}}' github.com/googleapis/librarian@main)
go run github.com/googleapis/librarian/cmd/librarian@${V} config set version ${V}
go run github.com/googleapis/librarian/cmd/librarian@${V} generate --all
git add .
git commit -m"chore: update librarian circa $(date +%Y-%m-%d)" .
```

Send the PR for review.

### Troubleshooting

See the [playbook](librarian-playbook.md).

## Formatting librarian.yaml

If you make manual changes to `librarian.yaml`, you should run `librarian tidy`
to automatically format and sort the file. This ensures consistency and
readability.

```bash
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
go run github.com/googleapis/librarian/cmd/librarian@${V} tidy
```

### Troubleshooting

Open a bug in the librarian repository.

## Making changes to `librarian`

Clone the `librarian` directory:

```bash
git -C .. clone git@github.com:googleapis/librarian
git -C ../librarian checkout -b fancy-swift-feature
```

Naturally you can choose to clone `librarian` into a different directory. Just
change the commands that follow.

You can make changes in the `librarian` directory as usual. To test them change
the normal commands to use the directory where your librarian changes live. For
example:

```bash
go -C ../librarian/cmd/librarian build && ../librarian/cmd/librarian/librarian generate --all
```

Once the changes work then send a PR in the librarian repo to make your changes.
Wait for the PR to be approved and merged.

The follow the instructions in the [Update librarian](#update-librarian) section.

### Testing library generation for an existing library

Sometimes it may be useful to re-generate an existing library, to test the
generation step, practice before generating a new library, or to test the
documentation. Note that these manual removal steps are only for temporarily
testing local regeneration; to permanently remove a decommissioned library,
follow [Offboard a library](#offboard-a-library).

We will use `google-cloud-secretmanager-v1` as an example. Start by removing the
existing library:

```shell
git rm -fr generated/swift-google-cloud-secretmanager-v1
# Remove the library from `librarian.yaml`
git commit -m"Remove for testing" generated/swift-google-cloud-secretmanager-v1
```

Now add the library back (get the library name from librarian yaml):

```shell
V=$(go run github.com/googleapis/librarian/cmd/librarian@latest config get version)
go run github.com/googleapis/librarian/cmd/librarian@${V} add google/cloud/secretmanager/v1
go run github.com/googleapis/librarian/cmd/librarian@${V} generate google-cloud-secretmanager-v1
```

[add new dependency]: #add-new-dependency
[generate new library]: #generate-new-library
[librarian.yaml]: https://github.com/googleapis/google-cloud-swift/blob/main/librarian.yaml
[sdk.yaml]: https://github.com/googleapis/librarian/blob/main/internal/serviceconfig/sdk.yaml
[set up development environment]: /doc/contributor/howto-guide-set-up-development-environment.md
[Installing Protobuf Compiler & Plugins]: /doc/contributor/howto-guide-set-up-development-environment.md#installing-protobuf-compiler-plugins
