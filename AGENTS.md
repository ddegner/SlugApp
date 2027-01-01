# Slug: development

Start with the [design philosophy](docs/design-philosophy.md) for the governing principles and their order of priority.

**Change `docs/design-philosophy.md` only when David explicitly asks to change the philosophy.** If a feature, fix or review raises a question about a principle, describe it for David and leave the philosophy unchanged.

The [design reference](docs/design-reference.md) describes how Slug: should work. Write each rule once, under the photographer’s task. Say which photos and files are affected, what changes, what stays put and what happens on failure. Apply the same rule to local and remote folders. Describe a difference beside the action only when access, transfer or another constraint changes the experience. Keep pairing and administration under Slug Server.

The code describes how Slug: implements those rules. Keep class names, source file lists, algorithms and cache details out of the reference. Share the implementation across entry points and locations wherever possible. If separate implementations are needed, explain why and how the tests will keep them consistent. An implementation change that preserves behavior needs no reference edit.

Keep test procedures in the [verification checklist](docs/verification-checklist.md) and automated tests. When intended behavior changes, update its rule, relevant checks and tests together. Exercise shared behavior in both locations where supported. Use [verification records](docs/verification.md) for past results. Treat [proposals and historical records](docs/development.md#document-guide) as context only.

For each significant feature change, include the **governing principle**, **expected behavior** and **regression test** in the pull request or change summary. Follow the [feature review example](docs/development.md#reviewing-a-feature-change).

## Local builds and tests

Run one Slug build at a time on this Mac, including across Codex sessions and worktrees. The [disposable runners](docs/development.md#build-and-test) and Mac server builder take the shared lock automatically. Prefix standalone `xcodebuild`, `swift build` and other direct build commands with `tools/with-build-lock`. Let queued builds wait.

Use [the disposable test runners](docs/development.md#build-and-test) for local runs. Keep fixtures, preferences, logs and test builds inside the run’s temporary directory. Clean up on success and failure. Preserve user-supplied inputs and explicitly requested results.

## Versioning

Every time you commit and push a set of changes, increase both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Version.xcconfig`. Include the increase in the same push. Check both values against the last pushed version so a prepared version bump counts once.

Slug and its built-in RAW preview helper share this file. When building or installing, verify that both bundles report the expected version and build number.

After a successful installation and verification, say only “Slug was installed.” Mention the helper or version checks only if there’s a problem. If installation or verification fails, explain what went wrong.
