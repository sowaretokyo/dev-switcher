# Dev Switcher — Roadmap

Updated: 2026-11-12. [日本語](../ROADMAP.md) · [Specification](SPEC.md)

## Implemented baseline

- Phase A: generalized managed-stack identities, observations, drivers, supervisors, confirmation plans, and runtime hints; Supabase uses the common path.
- Phase C: schema v4, migration with order-change notices, display-only tags, separate processes and stacks, custom ordinary-process stop commands, editor and JSON import.
- Phase B: Docker Compose resolution, observation, startup, adoption, recovery, and all-profile shutdown. Real Compose v5.5.0 checks were confirmed on 2026-11-12.
- Direct-directory discovery: package.json scripts and Compose candidates, explicit selection, manager evidence, source-change revalidation, and atomic form insertion. Recursive workspace discovery and Procfile remain out of scope.

## Japanese and English: implemented, native verification pending

The selected policy preserves Japanese and chooses Japanese or English from Mac/app language preferences. Translate interface text, application errors, confirmations, and the copied import guide. Keep user data, JSON keys, commands, and external logs unchanged. English product, architecture, and schema documents accompany the Japanese originals. See the Japanese roadmap for the latest verification status.

Implemented on 2026-11-12 with 757 translated messages after consolidating sentence fragments and removing unused keys, bundled resources, an English import guide, and CI validation. Build and catalog validation passed. All nine new localization tests passed; the complete run had 574 passing tests and the same 29 failures as the pre-change baseline, involving real-process identity and handoff. The runner required SwiftPM's `--disable-sandbox` option and a temporary scratch directory. English detail text and confirmation content were inspected in supplemental renders. Full native UI inspection (including AppKit fields and logs) and changing the app language through macOS settings remain unverified. No real Docker/Supabase lifecycle operations or distribution were performed for this change.

The same-day review also reused the placeholder pattern, shared startup language selection with the guide, and separated resource validation from writing. Missing English translations, mismatched placeholders, and a missing guide section were verified to leave generated files unchanged; stale-resource checking was also verified as read-only. Temporary rendering code and session build files, images, extraction scripts, and logs were removed after recording the results. Layout assertions remain in the test suite.

## Deferred readiness

Readiness was deferred by the PM on 2026-11-12. No concrete problem has yet justified the burden of configuring a confirmation URL. The tentative display-only implementation was withdrawn. Ordinary startup still uses the default three-second liveness check. Revisit readiness when “started but not responding” causes an actual workflow problem.

## Distribution: implementation ready, public release pending

On 2026-11-12, an MIT LICENSE, README, and a release workflow supporting public repositories were added. The workflow prepares a draft with Developer ID signed and notarized DMGs, including a fixed `DevSwitcher.dmg` asset. The license is bundled in both the DMG and the app. Sparkle 2.10.1 was added for automatic checks and user-initiated installation, with update menu commands, framework packaging/signing, signed appcast generation, and a first-time key setup script. The existing GitEdit key was reused and registered in the Dev Switcher GitHub secret/variable without generating or rotating keys.

Five new Swift tests and ten Python packaging tests passed. The complete Swift suite had 579 passes and the same 29 failures as before. Both CPU release builds, the universal app, nested ad-hoc signatures, bundled licenses, isolated menu/error UI, persistence of disabled automatic checks, and valid/tampered archive signature verification passed.

DMG creation failed because the runner could not configure a disk-image device; official appcast generation also failed because the extracted app was not recognized as a bundle in this execution environment. The appcast script was tested with the signing tool replaced by a fixture. Developer ID signing/notarization, publishing, and actual old-to-new installation remain unverified. The published v0.1.1 build has no Sparkle updater, so a pre-release update test requires a separate Sparkle-enabled older build and test feed. Making the repository public and publishing the new assets remain pending.

## Later candidates

Homebrew cask support requires a public download URL and stable versioning.

Menu-bar status/switching and a global hotkey may improve switching speed. They require consistent operation locking and progress across two interfaces, and a hotkey path for machines where the notch hides menu-bar items.

Other demand-driven candidates include Compose one-shot service classification, runtime-hint persistence during forced app termination, Expo QR/LAN/tunnel controls, combined process logs, and individual stack start/stop. Do not implement them as part of localization.

## Local file and log protection (2026-11-19)

Supabase configuration targets are checked before reading; environment files and nonregular files are rejected. App-owned directories use 700 and logs, including existing files, use 600. Links and files owned by others are rejected. An independent collector retains two 10 MiB generations per stream after app exit. Environments launched by an older version require a stop/start. Secret redaction is outside this change.

Rotation, tail initialization, and reads share the same locking contract. Skipped generations and persistence failures are reported. Rotation fixtures follow the production locking contract. Compose tests separately verify environment filtering/forbidden operations and short policy timeouts; production deadlines and safety checks are unchanged.

Verification: the user's ordinary-terminal run on 2026-11-19 passed all 621 tests in 65 suites in 4.488 seconds, with zero issues. Seven log tests and six Compose runtime tests each passed 50 repetitions. Build, 17 Python packaging tests, 767 localized messages, shell syntax, diff checks, and the universal helper for both CPU architectures passed. Output after launcher exit and the production 10 MiB boundary were also verified.

Runner limitation: the agent environment denies `kern.bootsessionuuid` with `EPERM`, causing 42 reports in hint persistence and handoff tests. SwiftPM's `--disable-sandbox` does not remove this restriction. No fixed ID or test skip is used; verify the full suite in an ordinary terminal. Xcode 27 resource-copy constraints required `--build-system native --disable-sandbox -Xswiftc -disable-sandbox`.

Final cleanup names the pipe endpoints and clarifies descriptor ownership, removes unused truncation/file creation from permission protection, and deletes the investigation-only diagnostic script and temporary logs. After cleanup, the build, 13 focused tests, 17 packaging tests, 767 localized messages, shell syntax, and diff checks passed. The full 621-test run in the agent environment reported only the same 42 issues across the same 28 tests as before cleanup. The ordinary-terminal success above predates this cleanup. Regression tests and verification results are retained.

Full native-app quit/relaunch/handoff, native error UI, and Intel hardware execution remain unverified. No signing, notarization, distribution, or real Docker/Supabase lifecycle operations were performed. Complete the checks in `DISTRIBUTION.md` before distribution.
