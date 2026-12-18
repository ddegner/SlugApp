# Slug: versioning

Every time you commit and push a set of changes, increase both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Version.xcconfig`. Include the increase in the same push. Check both values against the last pushed version so a prepared version bump counts once.

The app and RAW preview service share this file. When building or installing, verify that both bundles report the new version and build number.
