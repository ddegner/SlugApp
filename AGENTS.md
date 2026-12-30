# Slug: development

Start with the [design manifesto](docs/design-philosophy.md) when deciding how Slug: should work. Keep the governing principles there. Use the [design reference](docs/design-reference.md) for specific behavior, code responsibilities and [verification criteria](docs/design-reference.md#verification). Keep feature details in the reference and tests.

For each significant feature change, include the **governing principle**, **expected behavior** and **regression test** in the pull request or change summary. Follow the [feature review example](docs/development.md#reviewing-a-feature-change). Update the reference and tests together when intended behavior changes. Treat [proposals and historical records](docs/development.md#document-guide) as context only.

## Local builds and tests

Run one Slug build at a time on this Mac, including across Codex sessions and worktrees. The [disposable runners](docs/development.md#build-and-test) and Mac server builder take the shared lock automatically. Prefix standalone `xcodebuild`, `swift build` and other direct build commands with `tools/with-build-lock`. Let queued builds wait.

Use [the disposable test runners](docs/development.md#build-and-test) for local runs. Keep fixtures, preferences, logs and test builds inside the run’s temporary directory. Clean up on success and failure. Preserve user-supplied inputs and explicitly requested results.

## Versioning

Every time you commit and push a set of changes, increase both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Version.xcconfig`. Include the increase in the same push. Check both values against the last pushed version so a prepared version bump counts once.

Slug and its built-in RAW preview helper share this file. When building or installing, verify that both bundles report the expected version and build number.

After a successful installation and verification, say only “Slug was installed.” Mention the helper or version checks only if there’s a problem. If installation or verification fails, explain what went wrong.
