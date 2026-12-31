<!-- SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me> -->
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->

# AGENTS.md

Privacy-focused updatable contact cards via in-person exchange.
E2E encrypted, decentralized.

`AGENTS.md` is the single project instruction file (`CLAUDE.md` is a symlink to it).

## Quick Start

Always run `just` from the workspace root (never from a sub-repo).

```bash
just build [repo]         # Build Rust workspace or specific repo
just test [repo]          # Run tests
just check [repo]         # Format + clippy + tests (prefer --quiet)
just coverage             # Measure coverage (90%+ target for vauchi-core)
just drift                # Check cross-repo drift before MRs
just gitlab mr-create     # Open a merge request
just help                 # List all recipes
```

## Non-Negotiables

- **Principles, Strategy & Vocabulary**: Align with [docs/src/about/principles.md](docs/src/about/principles.md), `_private/strategy/vauchi-strategy.md` (product/comms rules, explicit non-goals, current gaps), and canonical terms in `_private/docs/CONTEXT.md`.
- **Alpha Closure Rule (until 2027-02-15)**: No new ADRs, no new lint rules, no `P2-*` tidying waves, no desktop work, and no `android-app/display/` deletion until `SC-86` (iOS + Android) and the physical/human alpha gates (`SC-37`, `SC-51`, `SC-52`, `SC-53`, `SC-72`, `SC-82`) close. One-in, one-out: deleting what a replacement supersedes belongs in the same MR, never in a later audit.
- **Visibility Boundary**: `docs/` is the public mdBook site (`docs.vauchi.app`). Never write plans, designs, investigations, audits, or ADRs to `docs/` — put them in `_private/docs/`.
- **Git & Protected `main`**: Never work directly on `main`, never force-push `main`, never use `--no-verify` or weaken tests to pass a check. Branch with `just git branch <name> [repos]`. Parallel sessions use workspace slots (`just slot status`), not git worktrees.
- **TDD & Specs**: Write a failing test first, implement minimally, then refactor. Test public API behavior (not private internals), keep production and test code separate, and trace behavioral tests to `features/*.feature`. See `.claude/docs/test-quality-rules.md`.
- **Crypto & Security**:
  - No custom crypto — use established libraries (`ed25519-dalek`, `sha2`, `hmac`, `hkdf`); `aws-lc-rs` is for TLS only (via rustls; never drop hybrid key exchange).
  - No `unsafe` in `vauchi-core`. Never mock crypto.
  - Validate untrusted input (QR payloads, card fields, relay messages, backups) at the parse boundary; reject invalid state-machine transitions explicitly; check file types by content and enforce size caps before decode.
  - Never leak key material, PII, or internal paths in logs or error `Display`/`Debug`.
- **Architecture (CoreUI / Humble UI)**: `vauchi-core` owns business logic, state machines, and hardware command/event contracts (`vauchi-platform` exposes minimal UniFFI bindings; `vauchi-protocol` holds shared serde-only relay types). Frontends stay thin.
- **Local Path Overrides**: Local dev uses `[patch]` blocks via `just setup-path-overrides`. Never commit `[patch]` blocks or their `Cargo.lock` churn.

## Skills

Domain and tooling skills live in `.agents/skills/` (shared with `.claude/skills` and `.kimi-code/skills`):

- **Code & Quality**: `rust-patterns`, `tdd-workflow`, `security-audit`, `security-scan`, `strategy-check`
- **Workspace & CI**: `repo-map`, `dependency-map`, `just-recipes`, `platform-bindings`, `ci-pipeline`, `ci-fix`
- **Device & E2E Testing**: `device-testing`, `android-device-automation`, `ios-device-automation`, `linux-e2e-testing`

## Reference Docs

- Operational facts (CI hosts, GitLab, builds, devices): `.claude/docs/operational-notes-infrastructure.md`, `.claude/docs/operational-notes-development.md`
- Architecture & security references: `.claude/docs/repo-organization.md`, `.claude/docs/exchange-protocol.md`, `.claude/docs/tls-backend-decisions.md`, `.claude/docs/local-bindings.md`, `.claude/docs/audit-scope.md`, `.claude/docs/test-quality-rules.md`
