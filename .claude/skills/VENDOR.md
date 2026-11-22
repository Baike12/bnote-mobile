# Vendored skills

These skills are third-party material, pinned by commit. They are project
scope only; the global `~/.claude/skills` is untouched.

| Directory | Source | Commit | License |
|---|---|---|---|
| `swiftui-pro/` | https://github.com/twostraws/SwiftUI-Agent-Skill | `f2920b63995263f57b3e198674e89a602efba6d2` | MIT (`swiftui-pro/LICENSE`) |
| `app-planner/`, `coding-best-practices/`, `navigation-patterns/`, `ui-review/`, `design-system/`, `sf-symbols/`, `typography/`, `test-contract/`, `tdd-bug-fix/` | https://github.com/rshankras/claude-code-apple-skills | `f9589828e222113d49c7bff417c33038802856ff` | MIT (`apple-skills-LICENSE`) |

Project override for every vendored skill:

- Deployment target is **iOS 18.0** (Swift 6). Ignore advice that requires
  iOS 19/26-only APIs, Liquid Glass, or other post-18 SDK features.
- Visual direction follows the system: SF Pro, semantic colors, native
  `NavigationStack` / `List` / sheets / SF Symbols. No custom navigation.
- Everything user-facing is Chinese; identifiers, comments and tests are English.
- Swift 6 strict concurrency is on: no `try!`, no force unwraps, no
  `@unchecked Sendable` unless the type is a documented framework adapter
  (e.g. the certificate-pinning delegate).
