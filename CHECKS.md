# Repository checks

Run `bash .github/check.sh` from the repository root. The same script runs on pull requests and pushes to main. You need Xcode 26.6 or later and Python 3. CI pins macOS 26 and Xcode 26.6.

- **Format:** `swift-format lint --strict` on every tracked Swift file, with the default rules, 4-space indents and 100 columns (`.swift-format`).
- **Compiler:** `CULPRIT_STRICT=1` makes warnings errors in the app and test targets. Dependencies are not affected, and neither is a plain `swift build`.
- **Build:** the release product, from the versions in `Package.resolved`. `ci.yml` packages the universal app separately.
- **Tests:** `swift test`.
- **Coverage:** 100% of lines, functions and regions in every tracked file under `Sources`. A file missing from the data fails the check. There are no exclusions.

Swift does not report branch coverage. Regions are the closest measure it has. They count each arm of an `if`, `guard`, `switch`, ternary, `&&` and `??`, but not every combination of conditions.

Tests signal only processes they start. The pause record, reap log, settings, login item, Finder, docker and `claude` are all stand-ins or live in a temporary folder. Views are laid out in a transparent window far off screen, which receives real clicks.
