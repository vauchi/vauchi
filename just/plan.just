# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later


# Release gate and evidence recipes

# Live v0.2.0 release readiness — generated from master plan (single source of truth)
[group('tests')]
test-release-gates: test-e2e-recipes test-certification-evidence
    python3 "{{justfile_directory()}}/tests/test_cucumber_worklist_recipe.py"
    python3 "{{justfile_directory()}}/tests/test_release_gates.py" "{{justfile_directory()}}/justfile"

[group('tests')]
test-certification-evidence:
    python3 -m unittest discover -s tests -p test_certification_evidence.py
    python3 -m unittest discover -s tests -p test_release_provenance.py

[group('tests')]
test-contract-compatibility:
    sh contract/ci/tests/check-schema-breaking.test.sh
    python3 contract/ci/tests/schema-restrictions.test.py

[group('tests')]
test-catalog-evidence:
    python3 contract/ci/tests/catalog-evidence.test.py

[group('tools')]
catalog-evidence repo output:
    python3 contract/ci/fetch-screen-catalog.py {{quote(output)}} --repo {{quote(repo)}}

# Exercise the real private-repository checklist parser and CLI (also run by private CI).
[group('tests')]
test-ship-checklist:
    python3 "{{justfile_directory()}}/_private/scripts/tests/ship-checklist.test.py"
    python3 "{{justfile_directory()}}/_private/scripts/tests/ship-checklist-cli.test.py"

# Collect the current automated certification lanes; native acceptance is separate.
[group('tools')]
certification-evidence pipeline output='target/release-evidence/certification.json':
    python3 -m tools.collect_release_evidence {{quote(pipeline)}} "$(git -C e2e rev-parse HEAD)" {{quote(output)}}

# Pin release inputs, then verify them again immediately before tagging.
[group('tools')]
release-provenance repo tag mode='record':
    python3 -m tools.release_provenance {{quote(repo)}} {{quote(tag)}} target/release-evidence/release-inputs.json --mode {{quote(mode)}}

# Report RG gates, hard ship criteria and SC/D checklist; fails while any is open
[group('tools')]
[script]
release-gates:
    set -euo pipefail
    python3 << 'PYEOF'
    import re, subprocess, sys
    from datetime import date
    from pathlib import Path

    sys.path.insert(0, "{{justfile_directory()}}")
    from tools.release_evidence import EvidenceError, read_report

    PLAN = "_private/docs/planning/master-plan.plan.md"
    CONFIG_DIR = Path("_private/infra/config")
    # The relay and ohttp-relay app deploys land through these destination
    # configs (`kamal deploy -c deploy.<svc>.yml -d production`), not through
    # deploy.combined.yml, which only boots kamal-proxy and its accessories.
    RELAY_PRODUCTION_CONFIG = Path(
        "_private/infra/config/deploy.relay.production.yml"
    )
    OHTTP_PRODUCTION_CONFIG = Path(
        "_private/infra/config/deploy.ohttp-relay.production.yml"
    )
    ADR_065 = Path(
        "_private/docs/decisions/"
        "adr-065-first-release-protocol-version-contract.md"
    )
    E2E_DIR = Path("e2e")
    CORE_REPO = Path("core")
    USABILITY_EVIDENCE = Path(
        "_private/docs/testing/usability/"
        "first-release-unassisted-sessions.md"
    )
    ACCESSIBILITY_EVIDENCE = Path(
        "_private/docs/testing/accessibility/"
        "native-frontend-acceptance.md"
    )
    PRIVACY_EVIDENCE = Path(
        "_private/docs/testing/privacy/"
        "service-boundary-no-decryptability.md"
    )
    OHTTP_FAIL_CLOSED_EVIDENCE = Path(
        "_private/docs/testing/privacy/"
        "ohttp-fail-closed.md"
    )
    FRONTEND_JOURNEY_EVIDENCE = Path(
        "_private/docs/testing/frontend/"
        "core-user-journey.md"
    )
    LOCAL_TWO_USER_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "local-two-user-propagation.md"
    )
    OHTTP_RELAY_TWO_USER_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "ohttp-relay-two-user-propagation.md"
    )
    SIX_DEVICE_CONVERGENCE_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "six-device-convergence.md"
    )
    EVERY_LINKED_DEVICE_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "every-linked-device-exchange.md"
    )
    SELECTABLE_EXCHANGE_EVIDENCE = Path(
        "_private/docs/testing/usability/"
        "selectable-exchange-mode-acceptance.md"
    )
    LONG_LIVED_CONTACT_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "long-lived-contact-continuity.md"
    )
    PRODUCTION_DISTRIBUTION_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "production-distribution.md"
    )
    USER_DATA_CONVERGENCE_EVIDENCE = Path(
        "_private/docs/testing/release/"
        "user-data-convergence.md"
    )
    PRODUCTION_CONSUMERS = (
        "android",
        "ios",
        "macos",
        "windows-app/windows-display",
        "linux-app/gtk-display",
        "linux-app/qt-display",
        "cli",
        "tui",
    )
    ALPHA_CONSUMERS = ("android", "ios")
    SUPPORTED_NATIVE_FRONTENDS = (
        "android",
        "ios",
        "macos",
        "windows-app/windows-display",
        "linux-app/gtk-display",
        "linux-app/qt-display",
    )
    ALPHA_NATIVE_FRONTENDS = ("android", "ios")

    def consumers_for_stage(stage):
        return ALPHA_CONSUMERS if stage == "alpha" else PRODUCTION_CONSUMERS

    def native_frontends_for_stage(stage):
        return ALPHA_NATIVE_FRONTENDS if stage == "alpha" else SUPPORTED_NATIVE_FRONTENDS
    FRONTEND_REPOS = (
        Path("android"),
        Path("ios"),
        Path("macos"),
        Path("windows-app"),
        Path("windows-display"),
        Path("gtk-display"),
        Path("qt-display"),
        Path("cli-display"),
        Path("tui-display"),
        Path("web-demo"),
    )
    HUMBLE_CHECKER = Path("scripts/scripts/humble_check.py")
    HUMBLE_RULES = Path("scripts/scripts/humble_check_rules.json")
    HUMBLE_BASELINE = Path("scripts/scripts/humble_check.baseline.json")

    def first_match(pattern, text):
        match = re.search(pattern, text, re.MULTILINE | re.DOTALL)
        return match.group(1).strip().strip('"\'') if match else ""

    RELEASE_STAGES = ("alpha", "beta", "release")

    def release_stage(plan_text):
        # Owner decision 2026-09-08: a distinct OHTTP operator is a
        # first-release requirement, not an alpha or beta one. A plan with no
        # declared stage is treated as the first release so the gate fails
        # closed rather than silently deferring.
        stage = first_match(
            r"(?m)^(?:>\s*)?\**Release stage\**:\s*(alpha|beta|release)\b",
            plan_text,
        )
        return stage if stage in RELEASE_STAGES else "release"

    def production_host_source(config):
        text = config.read_text()
        variable = first_match(r'ENV\.fetch\(\s*"([A-Za-z0-9_]+)"', text)
        if variable:
            return f"env {variable}"
        host = first_match(r"(?m)^\s+hosts:\s*\n\s+-\s*\"?([A-Za-z0-9_.-]+)", text)
        return f"host {host}" if host else ""

    def production_host_failures():
        failures = []
        sources = {}
        for name, config in (
            ("relay", RELAY_PRODUCTION_CONFIG),
            ("OHTTP relay", OHTTP_PRODUCTION_CONFIG),
        ):
            if not config.is_file():
                failures.append(f"{config.name} is missing")
                continue
            sources[name] = production_host_source(config)
            if not sources[name]:
                failures.append(f"{config.name} declares no production host")
        relay, ohttp = sources.get("relay"), sources.get("OHTTP relay")
        if relay and ohttp and relay == ohttp:
            failures.append(
                "relay and OHTTP relay production deploys share host source "
                f"'{relay}'"
            )
        return failures

    def service_operator(service):
        # The operator label lives in the service's own Kamal config, or its
        # production destination override (#30: the OHTTP relay deploys from
        # deploy.ohttp-relay.yml to its own host, not from the combined file).
        for config in (
            CONFIG_DIR / f"deploy.{service}.production.yml",
            CONFIG_DIR / f"deploy.{service}.yml",
        ):
            if config.is_file():
                operator = first_match(
                    r"(?m)^\s+app\.vauchi\.operator:\s*\"?([^\"\n#]+)\"?\s*$",
                    config.read_text(),
                )
                if operator:
                    return operator
        return ""

    def release_config_report(stage="release"):
        failures = production_host_failures()
        deferrals = []
        relay_operator = service_operator("relay")
        ohttp_operator = service_operator("ohttp-relay")
        if not relay_operator:
            failures.append(
                "application relay operator identity label "
                "app.vauchi.operator is not declared"
            )
        if not ohttp_operator:
            failures.append(
                "OHTTP relay operator identity label app.vauchi.operator "
                "is not declared"
            )
        if relay_operator and ohttp_operator and relay_operator == ohttp_operator:
            if stage == "release":
                failures.append(
                    f"operator identities are not distinct ('{relay_operator}')"
                )
            else:
                deferrals.append(
                    f"one operator ('{relay_operator}') runs both hops"
                )
        return failures, deferrals

    def protocol_v2_failures(plan_text):
        failures = []
        if "ADR-065" not in plan_text:
            failures.append("master plan does not cite ADR-065")
        if not ADR_065.is_file():
            failures.append(f"{ADR_065} is missing")
            return failures

        adr_text = ADR_065.read_text()
        status_match = re.search(
            r"(?m)^\*\*Status\*\*:\s*([^\n]+)$",
            adr_text,
        )
        status = status_match.group(1).strip() if status_match else ""
        if status != "Accepted":
            failures.append(
                f"ADR-065 status is {status or 'missing'}, not Accepted"
            )
        return failures

    def e2e_ignored_test_failures(required_state):
        failures = []
        if not E2E_DIR.is_dir():
            return ["e2e test tree is missing"]

        rust_files = list(E2E_DIR.rglob("*.rs"))
        ignored_count = 0
        for rust_file in rust_files:
            ignored_count += len(
                re.findall(r"(?m)^\s*#\s*\[\s*ignore\s*\]", rust_file.read_text())
            )

        ceiling_match = re.search(r"\bno more than\s+(\d+)\b", required_state)
        if not ceiling_match:
            failures.append(
                "E2E ignored-test required state does not declare a ceiling"
            )
            return failures
        ceiling = int(ceiling_match.group(1))
        if ignored_count > ceiling:
            failures.append(
                f"{ignored_count} ignored Rust E2E test(s), expected "
                f"no more than {ceiling}"
            )
        return failures

    def core_binding_release_failures():
        evidence_paths = []
        if user_data_convergence_done:
            evidence_paths.append(USER_DATA_CONVERGENCE_EVIDENCE)
        if production_distribution_done:
            evidence_paths.append(PRODUCTION_DISTRIBUTION_EVIDENCE)

        failures = []
        evidence_tags = []
        for evidence_path in evidence_paths:
            if not evidence_path.is_file():
                failures.append(
                    f"{evidence_path.name} cannot name the core binding tag"
                )
                continue
            matches = re.findall(
                r"(?m)^\s*core binding tag:\s*"
                r"(v(?:0|[1-9][0-9]*)\."
                r"(?:0|[1-9][0-9]*)\."
                r"(?:0|[1-9][0-9]*))\s*$",
                evidence_path.read_text(errors="ignore"),
            )
            if len(matches) != 1:
                failures.append(
                    f"{evidence_path.name} must declare exactly one "
                    "'core binding tag: vX.Y.Z'"
                )
                continue
            evidence_tags.append(matches[0])

        distinct_tags = sorted(set(evidence_tags))
        if len(distinct_tags) > 1:
            failures.append(
                "binding evidence names conflicting core tags: "
                + ", ".join(distinct_tags)
            )
        if failures or not distinct_tags:
            return failures

        required_tag = distinct_tags[0]
        if not CORE_REPO.is_dir():
            return ["core repository is missing"]
        result = subprocess.run(
            [
                "git",
                "-C",
                str(CORE_REPO),
                "tag",
                "--list",
                required_tag,
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            return [f"cannot inspect core tags: {result.stderr.strip()}"]
        if result.stdout.strip() != required_tag:
            return [f"required core tag {required_tag} is missing"]
        return []

    def humble_ui_failures():
        failures = []
        todo_count = 0
        for frontend_repo in FRONTEND_REPOS:
            if not frontend_repo.is_dir():
                continue
            for path in frontend_repo.rglob("*"):
                if not path.is_file():
                    continue
                if ".git" in path.parts:
                    continue
                try:
                    todo_count += path.read_text(errors="ignore").count("TODO(HUMBLE)")
                except OSError:
                    continue

        if todo_count > 0:
            failures.append(f"{todo_count} TODO(HUMBLE) site(s) remain")

        required_paths = (HUMBLE_CHECKER, HUMBLE_RULES, HUMBLE_BASELINE)
        missing_paths = [path for path in required_paths if not path.is_file()]
        if missing_paths:
            failures.extend(f"{path} is missing" for path in missing_paths)
            return failures

        result = subprocess.run(
            [
                sys.executable,
                str(HUMBLE_CHECKER),
                "--workspace-root",
                ".",
                "--config",
                str(HUMBLE_RULES),
                "--check",
                str(HUMBLE_BASELINE),
                "--release-zero",
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            output = "\n".join(
                part.strip() for part in (result.stdout, result.stderr) if part.strip()
            )
            failures.extend(
                output.splitlines()
                if output
                else ["Humble UI release-zero checker failed without output"]
            )
        return failures

    def usability_evidence_failures():
        if not USABILITY_EVIDENCE.is_file():
            return [f"{USABILITY_EVIDENCE.name} is missing"]

        evidence_text = USABILITY_EVIDENCE.read_text(errors="ignore")
        failures = []
        required_phrases = {
            "representative": "representative users",
            "unassisted": "unassisted central journey",
            "approved study protocol": "approved study protocol",
        }
        lowered = evidence_text.lower()
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} evidence is missing")

        session_count = len(
            re.findall(r"(?mi)^\s*-\s+Session\s+\d+\s*:", evidence_text)
        )
        if session_count < 3:
            failures.append(
                f"{session_count} unassisted session record(s), expected at least 3"
            )
        return failures

    def accessibility_evidence_failures(stage="release"):
        if not ACCESSIBILITY_EVIDENCE.is_file():
            return [f"{ACCESSIBILITY_EVIDENCE.name} is missing"]

        evidence_text = ACCESSIBILITY_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        # A pass is required per supported native frontend — listing the
        # frontend names anywhere in the document is not evidence.
        for frontend in native_frontends_for_stage(stage):
            phrase = f"{frontend} accessibility acceptance: passed"
            if phrase not in lowered:
                failures.append(f"{phrase} evidence is missing")
        if "physical screen-reader" not in lowered:
            failures.append("physical screen-reader walkthrough evidence is missing")
        if "blocking accessibility defects: zero" not in lowered:
            failures.append("zero blocking accessibility defects evidence is missing")
        return failures

    def service_boundary_privacy_failures():
        if not PRIVACY_EVIDENCE.is_file():
            return [f"{PRIVACY_EVIDENCE.name} is missing"]

        evidence_text = PRIVACY_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "relay storage": "relay storage inspection",
            "ohttp relay storage": "OHTTP relay storage inspection",
            "logs": "log inspection",
            "metrics": "metrics inspection",
            "traces": "trace inspection",
            "configuration": "configuration inspection",
            "service-held secrets": "service-held secret inspection",
            "plaintext/key access: none": "plaintext/key access negative evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def ohttp_fail_closed_failures(stage="release"):
        if not OHTTP_FAIL_CLOSED_EVIDENCE.is_file():
            return [f"{OHTTP_FAIL_CLOSED_EVIDENCE.name} is missing"]

        evidence_text = OHTTP_FAIL_CLOSED_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        for consumer in consumers_for_stage(stage):
            if consumer not in lowered:
                failures.append(f"{consumer} fail-closed evidence is missing")

        required_phrases = {
            "plaintext path: fails closed": "plaintext path fail-closed evidence",
            "tls-only path: fails closed": "TLS-only path fail-closed evidence",
            "direct path: fails closed": "direct path fail-closed evidence",
            "bootstrap path: fails closed": "bootstrap path fail-closed evidence",
            "reachability-probe path: fails closed": (
                "reachability-probe path fail-closed evidence"
            ),
            "no bypass": "no-bypass evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def frontend_journey_failures(stage="release"):
        if not FRONTEND_JOURNEY_EVIDENCE.is_file():
            return [f"{FRONTEND_JOURNEY_EVIDENCE.name} is missing"]

        evidence_text = FRONTEND_JOURNEY_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        # Per-consumer matrix: a global "create card: passed" line cannot
        # stand in for a consumer that never ran the journey.
        journeys = (
            "create card",
            "edit card",
            "exchange contact",
            "receive update",
            "ignore",
        )
        for consumer in consumers_for_stage(stage):
            for journey in journeys:
                phrase = f"{consumer} {journey}: passed"
                if phrase not in lowered:
                    failures.append(f"{phrase} evidence is missing")
        return failures

    def local_two_user_failures():
        if not LOCAL_TWO_USER_EVIDENCE.is_file():
            return [f"{LOCAL_TWO_USER_EVIDENCE.name} is missing"]

        evidence_text = LOCAL_TWO_USER_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "local two-user: passed": "local two-user evidence",
            "in-person local-only no-relay run: passed": "in-person local-only no-relay evidence",
            "offline mode blocks ohttp+relay: passed": "offline mode relay blocking evidence",
            "real-device in-person ble exchange: passed": "real-device in-person BLE evidence",
            "representative two-device run: passed": (
                "representative two-device run evidence"
            ),
            "mutual exchange: passed": "mutual exchange evidence",
            "update propagation: passed": "update propagation evidence",
            "exact-value assertions: passed": "exact-value assertion evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def ohttp_relay_two_user_failures():
        if not OHTTP_RELAY_TWO_USER_EVIDENCE.is_file():
            return [f"{OHTTP_RELAY_TWO_USER_EVIDENCE.name} is missing"]

        evidence_text = OHTTP_RELAY_TWO_USER_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "split-ohttp two-user: passed": "split-OHTTP two-user evidence",
            "default online sync via ohttp+relay: passed": "default OHTTP+relay sync evidence",
            "in-person to ohttp+relay channel change: passed": (
                "in-person to OHTTP+relay channel change evidence"
            ),
            "ohttp+relay to in-person channel change: passed": (
                "OHTTP+relay to in-person channel change evidence"
            ),
            "alternating channel updates: passed": (
                "alternating channel update evidence"
            ),
            "both privacy hops: passed": "both privacy hops evidence",
            "ohttp relay: passed": "OHTTP relay evidence",
            "application relay: passed": "application relay evidence",
            "exchange propagation: passed": "exchange propagation evidence",
            "update propagation: passed": "update propagation evidence",
            "exact-value assertions: passed": "exact-value assertion evidence",
            "blocking e2e pipeline: passed": "blocking E2E pipeline evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def six_device_convergence_failures():
        if not SIX_DEVICE_CONVERGENCE_EVIDENCE.is_file():
            return [f"{SIX_DEVICE_CONVERGENCE_EVIDENCE.name} is missing"]

        evidence_text = SIX_DEVICE_CONVERGENCE_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "six-device topology: passed": "six-device topology evidence",
            "alice devices: a1, a2, a3": "Alice A1/A2/A3 evidence",
            "bob devices: b1, b2, b3": "Bob B1/B2/B3 evidence",
            "three linked devices per user: passed": (
                "three-linked-devices-per-user evidence"
            ),
            "socket-backed topology: passed": "socket-backed topology evidence",
            "real link ceremony: passed": "real link ceremony evidence",
            "convergence at every target: passed": (
                "convergence-at-every-target evidence"
            ),
            "reorder and duplicate handling: passed": (
                "reorder/duplicate handling evidence"
            ),
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        # Fault and device-lifecycle contract from the multi-device ratchet
        # topology record's six-device matrix: convergence must also hold
        # under concurrent writes, offline catch-up, relay restart, and the
        # device lifecycle (revocation, replacement, clock skew).
        for phrase in (
            "simultaneous edits: passed",
            "offline catch-up: passed",
            "relay restart during delivery: passed",
            "device revocation: passed",
            "device replacement: passed",
            "clock skew: passed",
        ):
            if phrase not in lowered:
                failures.append(f"{phrase} evidence is missing")
        return failures

    def every_linked_device_failures():
        if not EVERY_LINKED_DEVICE_EVIDENCE.is_file():
            return [f"{EVERY_LINKED_DEVICE_EVIDENCE.name} is missing"]

        evidence_text = EVERY_LINKED_DEVICE_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "active linked devices: a1, a2, a3, b1, b2, b3": (
                "active linked device inventory evidence"
            ),
            "exchange from every active device: passed": (
                "exchange-from-every-active-device evidence"
            ),
            "update from every active device: passed": (
                "update-from-every-active-device evidence"
            ),
            "secondary device initiation: passed": "secondary device initiation evidence",
            "third device initiation: passed": "third device initiation evidence",
            "independent per-device ratchet sessions: passed": (
                "independent per-device ratchet evidence"
            ),
            "nine-pair ratchet matrix: passed": "nine-pair ratchet matrix evidence",
            "sender-token wire inspection: passed": (
                "sender-token wire inspection evidence"
            ),
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        # The ratchet-topology record lists Bob-originated updates as
        # remaining six-device work; per-device exchange evidence must
        # prove both directions, not only Alice-originated fan-out.
        phrase = "bob-originated updates: passed"
        if phrase not in lowered:
            failures.append(f"{phrase} evidence is missing")
        return failures

    def selectable_exchange_failures():
        if not SELECTABLE_EXCHANGE_EVIDENCE.is_file():
            return [f"{SELECTABLE_EXCHANGE_EVIDENCE.name} is missing"]

        evidence_text = SELECTABLE_EXCHANGE_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "selectable exchange modes: passed": (
                "selectable exchange modes acceptance evidence"
            ),
            "functionality: passed": "functionality acceptance evidence",
            "latency: accepted": "latency acceptance evidence",
            "enjoyment: accepted": "enjoyment acceptance evidence",
            "accessibility: passed": "accessibility acceptance evidence",
            "cancellation: passed": "cancellation acceptance evidence",
            "retry: passed": "retry acceptance evidence",
            "recovery: passed": "recovery acceptance evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def long_lived_contact_failures():
        if not LONG_LIVED_CONTACT_EVIDENCE.is_file():
            return [f"{LONG_LIVED_CONTACT_EVIDENCE.name} is missing"]

        evidence_text = LONG_LIVED_CONTACT_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "long-lived contact continuity: passed": (
                "long-lived contact continuity evidence"
            ),
            "channel-independent updates: passed": (
                "channel-independent update continuity evidence"
            ),
            "composite longitudinal scenario: passed": (
                "composite longitudinal scenario evidence"
            ),
            "clock-driven scenario: passed": "clock-driven scenario evidence",
            "exchange remains useful: passed": (
                "exchange remains useful evidence"
            ),
            "permitted detail changes: passed": (
                "permitted detail change evidence"
            ),
            "offline catch-up: passed": "offline catch-up evidence",
            "device add/revoke/replace: passed": (
                "device add/revoke/replace evidence"
            ),
            "archive/unarchive: passed": "archive/unarchive evidence",
            "block behavior: passed": "block behavior evidence",
            "ignore semantics: accepted": "accepted ignore semantics evidence",
            "ignored relationship behavior: passed": (
                "ignored relationship behavior evidence"
            ),
            "no re-exchange required: passed": "no re-exchange evidence",
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    def production_distribution_failures(stage="release"):
        if not PRODUCTION_DISTRIBUTION_EVIDENCE.is_file():
            return [f"{PRODUCTION_DISTRIBUTION_EVIDENCE.name} is missing"]

        evidence_text = PRODUCTION_DISTRIBUTION_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        # Per-consumer matrix: every consumer proves signing, packaging,
        # installation, and its distribution-channel acceptance. Store
        # submission applies to the P0 store platforms (App Store, Google
        # Play — problem 2026-06-11-store-submission-blockers); notarization
        # applies to the Apple platforms.
        steps = (
            "signing",
            "packaging",
            "installation",
            "distribution-channel acceptance",
        )
        for consumer in consumers_for_stage(stage):
            for step in steps:
                phrase = f"{consumer} {step}: passed"
                if phrase not in lowered:
                    failures.append(f"{phrase} evidence is missing")
        for consumer in ("android", "ios"):
            phrase = f"{consumer} store submission: passed"
            if phrase not in lowered:
                failures.append(f"{phrase} evidence is missing")
        notarized_platforms = ("ios",) if stage == "alpha" else ("ios", "macos")
        for consumer in notarized_platforms:
            phrase = f"{consumer} notarization: passed"
            if phrase not in lowered:
                failures.append(f"{phrase} evidence is missing")
        return failures

    def user_data_convergence_failures():
        if not USER_DATA_CONVERGENCE_EVIDENCE.is_file():
            return [f"{USER_DATA_CONVERGENCE_EVIDENCE.name} is missing"]

        evidence_text = USER_DATA_CONVERGENCE_EVIDENCE.read_text(errors="ignore")
        lowered = evidence_text.lower()
        failures = []
        required_phrases = {
            "user data convergence: passed": "user data convergence evidence",
            "complete owner-private state convergence: passed": (
                "complete owner-private state convergence evidence"
            ),
            "myinfo update/removal: passed": "MyInfo update/removal evidence",
            "presentation cards: passed": "presentation-card evidence",
            "group identity/membership/visibility/overrides: passed": (
                "group identity/membership/visibility/override evidence"
            ),
            "tag change/deletion: passed": "tag change/deletion evidence",
            "contacts/private notes: passed": "contacts/private notes evidence",
            "all six devices synchronized: passed": (
                "all-six-devices synchronized evidence"
            ),
            "canonical owner-private state: passed": (
                "canonical owner-private state evidence"
            ),
            "permitted presentation state only: passed": (
                "permitted presentation state evidence"
            ),
            "no private state leaked to bob or relay: passed": (
                "private-state non-leakage evidence"
            ),
            "adr-020 deterministic convergence: passed": (
                "ADR-020 deterministic convergence evidence"
            ),
        }
        for phrase, label in required_phrases.items():
            if phrase not in lowered:
                failures.append(f"{label} is missing")
        return failures

    try:
        with open(PLAN) as f:
            text = f.read()
    except FileNotFoundError:
        print(f"ERROR: {PLAN} not found", file=sys.stderr)
        sys.exit(1)

    gate_matches = list(re.finditer(
        r'^\s+-\s+(?:(\[x\])\s+)?(RG-(\d+))\s+—\s+(.+?)\s*$',
        text,
        re.MULTILINE | re.IGNORECASE,
    ))
    if not gate_matches:
        print("ERROR: no RG release gates found in master plan", file=sys.stderr)
        sys.exit(2)

    expected_ids = {f"RG-{number}" for number in range(1, 17)}
    found_ids = {match.group(2).upper() for match in gate_matches}
    if found_ids != expected_ids or len(gate_matches) != len(expected_ids):
        missing = sorted(expected_ids - found_ids, key=lambda gid: int(gid[3:]))
        unexpected = sorted(found_ids - expected_ids)
        details = []
        if missing:
            details.append(f"missing: {', '.join(missing)}")
        if unexpected:
            details.append(f"unexpected: {', '.join(unexpected)}")
        if len(gate_matches) != len(found_ids):
            details.append("duplicate RG task IDs")
        print(
            "ERROR: expected RG-1 through RG-16 exactly once"
            + (f" ({'; '.join(details)})" if details else ""),
            file=sys.stderr,
        )
        sys.exit(2)

    ship_criteria = []
    expected_ship_criteria = {
        "Protocol v2",
        "E2E ignored tests",
    }
    table_match = re.search(
        r"(?ms)^\*\*Ship criteria\*\*\n\n(?P<table>(?:^\|.*\|\n)+)",
        text,
    )
    if not table_match:
        print("ERROR: Ship criteria table not found in master plan", file=sys.stderr)
        sys.exit(2)

    for row in table_match.group("table").splitlines():
        cells = [cell.strip() for cell in row.strip().strip("|").split("|")]
        if len(cells) != 3:
            continue
        criterion, required_state, classification = cells
        if (
            criterion == "Criterion"
            or set(criterion) == {"-"}
            or classification.lower() != "hard"
        ):
            continue
        # Rows that name RG coverage are enforced by the RG checkbox list
        # above. Keep this section for hard criteria that otherwise had no
        # executable representation.
        if re.search(r"\bRG-\d+\b", criterion):
            continue
        done = False
        done_match = re.match(r"^\[x\]\s+(.+)$", criterion, re.IGNORECASE)
        if done_match:
            done = True
            criterion = done_match.group(1).strip()
        ship_criteria.append(
            (
                criterion,
                required_state,
                done,
            )
        )

    found_ship_criteria = {criterion for criterion, _state, _done in ship_criteria}
    if found_ship_criteria != expected_ship_criteria:
        missing = sorted(expected_ship_criteria - found_ship_criteria)
        unexpected = sorted(found_ship_criteria - expected_ship_criteria)
        details = []
        if missing:
            details.append(f"missing: {', '.join(missing)}")
        if unexpected:
            details.append(f"unexpected: {', '.join(unexpected)}")
        print(
            "ERROR: expected hard ship criteria exactly once"
            + (f" ({'; '.join(details)})" if details else ""),
            file=sys.stderr,
        )
        sys.exit(2)

    stage = release_stage(text)
    hard = sorted(
        [
            (
                match.group(2).upper(),
                match.group(4).strip(),
                match.group(1) is not None,
                (
                    "deferred to beta stage"
                    if (stage == "alpha" and match.group(2).upper() == "RG-11")
                    else ""
                ),
            )
            for match in gate_matches
        ],
        key=lambda gate: int(gate[0][3:]),
    )

    # --- Output ---
    done_hard = [h for h in hard if h[2]]
    open_hard = [
        h for h in hard
        if not h[2] and not (stage == "alpha" and h[0] == "RG-11")
    ]
    done_ship = [criterion for criterion in ship_criteria if criterion[2]]
    open_ship = [criterion for criterion in ship_criteria if not criterion[2]]
    frontend_journey_done = any(
        gid == "RG-1" and done
        for gid, _name, done, _detail in hard
    )
    local_two_user_done = any(
        gid == "RG-2" and done
        for gid, _name, done, _detail in hard
    )
    ohttp_relay_two_user_done = any(
        gid == "RG-3" and done
        for gid, _name, done, _detail in hard
    )
    six_device_convergence_done = any(
        gid == "RG-4" and done
        for gid, _name, done, _detail in hard
    )
    every_linked_device_done = any(
        gid == "RG-5" and done
        for gid, _name, done, _detail in hard
    )
    rg7_done = any(gid == "RG-7" and done for gid, _name, done, _detail in hard)
    privacy_done = any(
        gid == "RG-6" and done
        for gid, _name, done, _detail in hard
    )
    ohttp_fail_closed_done = any(
        gid == "RG-8" and done
        for gid, _name, done, _detail in hard
    )
    selectable_exchange_done = any(
        gid == "RG-9" and done
        for gid, _name, done, _detail in hard
    )
    binding_release_done = any(
        gid in {"RG-10", "RG-14"} and done
        for gid, _name, done, _detail in hard
    )
    user_data_convergence_done = any(
        gid == "RG-10" and done
        for gid, _name, done, _detail in hard
    )
    production_distribution_done = any(
        gid == "RG-14" and done
        for gid, _name, done, _detail in hard
    )
    humble_ui_done = any(
        gid == "RG-11" and done
        for gid, _name, done, _detail in hard
    )
    accessibility_done = any(
        gid == "RG-12" and done
        for gid, _name, done, _detail in hard
    )
    usability_done = any(
        gid == "RG-13" and done
        for gid, _name, done, _detail in hard
    )
    long_lived_contact_done = any(
        gid == "RG-15" and done
        for gid, _name, done, _detail in hard
    )
    frontend_journey_failures = (
        frontend_journey_failures(stage) if frontend_journey_done else []
    )
    local_two_user_failures = (
        local_two_user_failures() if local_two_user_done else []
    )
    ohttp_relay_two_user_failures = (
        ohttp_relay_two_user_failures() if ohttp_relay_two_user_done else []
    )
    six_device_convergence_failures = (
        six_device_convergence_failures() if six_device_convergence_done else []
    )
    every_linked_device_failures = (
        every_linked_device_failures() if every_linked_device_done else []
    )
    config_failures, config_deferrals = (
        release_config_report(stage) if rg7_done else ([], [])
    )
    service_boundary_privacy_failures = (
        service_boundary_privacy_failures() if privacy_done else []
    )
    ohttp_fail_closed_failures = (
        ohttp_fail_closed_failures(stage) if ohttp_fail_closed_done else []
    )
    selectable_exchange_failures = (
        selectable_exchange_failures() if selectable_exchange_done else []
    )
    core_binding_release_failures = (
        core_binding_release_failures() if binding_release_done else []
    )
    user_data_convergence_failures = (
        user_data_convergence_failures() if user_data_convergence_done else []
    )
    production_distribution_failures = (
        production_distribution_failures(stage) if production_distribution_done else []
    )
    humble_ui_deferrals = (
        ["display-only shell gate across all frontends (SC-01) deferred until beta stage (#1658)"]
        if stage == "alpha"
        else []
    )
    humble_ui_failures = (
        humble_ui_failures() if (humble_ui_done and stage != "alpha") else []
    )
    accessibility_evidence_failures = (
        accessibility_evidence_failures(stage) if accessibility_done else []
    )
    usability_evidence_failures = (
        usability_evidence_failures() if usability_done else []
    )
    long_lived_contact_failures = (
        long_lived_contact_failures() if long_lived_contact_done else []
    )
    protocol_v2_done = any(
        criterion == "Protocol v2" and done
        for criterion, _required_state, done in ship_criteria
    )
    protocol_v2_evidence_failures = (
        protocol_v2_failures(text) if protocol_v2_done else []
    )
    e2e_ignored_done = any(
        criterion == "E2E ignored tests" and done
        for criterion, _required_state, done in ship_criteria
    )
    e2e_ignored_required_state = next(
        (
            required_state
            for criterion, required_state, _done in ship_criteria
            if criterion == "E2E ignored tests"
        ),
        "",
    )
    e2e_ignored_test_failures = (
        e2e_ignored_test_failures(e2e_ignored_required_state)
        if e2e_ignored_done else []
    )
    status_failures = []
    if done_hard and re.search(
        r"\bAll\s+16\s+release\s+gates\s+are\s+open\b",
        text,
        re.IGNORECASE,
    ):
        status_failures.append(
            "master plan says all 16 gates are open but "
            f"{len(done_hard)} RG gate(s) are checked complete"
        )

    certification_failures = []
    certification_summary = None
    if any(done and gid in {"RG-2", "RG-3", "RG-4", "RG-5", "RG-6", "RG-7", "RG-8", "RG-10", "RG-15"}
           for gid, _name, done, _detail in hard):
        try:
            e2e_revision = subprocess.run(
                ["git", "-C", "e2e", "rev-parse", "HEAD"], check=True,
                capture_output=True, text=True, timeout=10,
            ).stdout.strip()
            certification_summary = read_report(
                "target/release-evidence/certification.json", e2e_revision,
            )
        except EvidenceError as error:
            certification_failures.append(str(error))
        except (OSError, subprocess.SubprocessError):
            certification_failures.append("certification evidence: E2E revision unavailable")

    try:
        checklist_count = subprocess.run(
            [sys.executable, "-I", "_private/scripts/ship-checklist.py", "--count"],
            check=False, capture_output=True, text=True, timeout=30,
        )
        checklist_passed = checklist_count.returncode == 0
        checklist_summary = (checklist_count.stdout + checklist_count.stderr).strip()
    except (OSError, subprocess.SubprocessError) as error:
        checklist_passed = False
        checklist_summary = f"Cannot count the ship checklist: {error}"

    print(f"Production Release Readiness — {date.today()}")
    print("Sources: master-plan.plan.md and first-release ship checklist\n")

    print(f"HARD GATES ({len(done_hard)}/{len(hard)} done):")
    for gid, name, done, detail in hard:
        icon = "DONE" if done else "TODO"
        suffix = f"  ({detail})" if detail and not done else ""
        print(f"  [{icon}]  #{gid:<6s} {name}{suffix}")

    if ship_criteria:
        print(f"\nHARD SHIP CRITERIA ({len(done_ship)}/{len(ship_criteria)} done):")
        for criterion, required_state, done in ship_criteria:
            icon = "DONE" if done else "TODO"
            print(f"  [{icon}]  {criterion} — {required_state}")

    print("\nSHIP CHECKLIST:")
    for line in checklist_summary.splitlines():
        print(f"  {line}")
    if not checklist_passed:
        print("\n  >>> ship checklist blocks release (open items or count failure) <<<")

    if open_hard:
        print(f"\n  >>> {len(open_hard)} HARD GATE(s) block release <<<")
    if open_ship:
        print(f"\n  >>> {len(open_ship)} HARD SHIP CRITERIA block release <<<")
    if status_failures:
        print("\n  >>> master-plan status contradiction <<<")
        for failure in status_failures:
            print(f"      - {failure}")
    if config_failures:
        print("\n  >>> RG-7 release config failure <<<")
        for failure in config_failures:
            print(f"      - {failure}")
        print(
            "      ADR-037 requires distinct OHTTP gateway and application "
            "relay operators."
        )
    if config_deferrals:
        print(
            f"\n  >>> RG-7 distinct-operator requirement deferred "
            f"({stage} stage) <<<"
        )
        for deferral in config_deferrals:
            print(f"      - {deferral}")
        print(
            "      Owner decision 2026-09-08: one operator runs both hops "
            "until the first release (ADR-037 addendum 2026-09-08)."
        )
    if humble_ui_deferrals:
        print(f"\n  >>> RG-11 Humble UI gate deferred ({stage} stage) <<<")
        for deferral in humble_ui_deferrals:
            print(f"      - {deferral}")
    if service_boundary_privacy_failures:
        print("\n  >>> RG-6 service-boundary privacy evidence failure <<<")
        for failure in service_boundary_privacy_failures:
            print(f"      - {failure}")
    if frontend_journey_failures:
        print("\n  >>> RG-1 frontend journey evidence failure <<<")
        for failure in frontend_journey_failures:
            print(f"      - {failure}")
    if local_two_user_failures:
        print("\n  >>> RG-2 local two-user evidence failure <<<")
        for failure in local_two_user_failures:
            print(f"      - {failure}")
    if ohttp_relay_two_user_failures:
        print("\n  >>> RG-3 OHTTP relay evidence failure <<<")
        for failure in ohttp_relay_two_user_failures:
            print(f"      - {failure}")
    if six_device_convergence_failures:
        print("\n  >>> RG-4 six-device convergence evidence failure <<<")
        for failure in six_device_convergence_failures:
            print(f"      - {failure}")
    if every_linked_device_failures:
        print("\n  >>> RG-5 every-linked-device evidence failure <<<")
        for failure in every_linked_device_failures:
            print(f"      - {failure}")
    if ohttp_fail_closed_failures:
        print("\n  >>> RG-8 OHTTP fail-closed evidence failure <<<")
        for failure in ohttp_fail_closed_failures:
            print(f"      - {failure}")
    if selectable_exchange_failures:
        print("\n  >>> RG-9 selectable exchange evidence failure <<<")
        for failure in selectable_exchange_failures:
            print(f"      - {failure}")
    if protocol_v2_evidence_failures:
        print("\n  >>> Protocol v2 evidence failure <<<")
        for failure in protocol_v2_evidence_failures:
            print(f"      - {failure}")
    if e2e_ignored_test_failures:
        print("\n  >>> E2E ignored-test evidence failure <<<")
        for failure in e2e_ignored_test_failures:
            print(f"      - {failure}")
    if core_binding_release_failures:
        print("\n  >>> Core binding release evidence failure <<<")
        for failure in core_binding_release_failures:
            print(f"      - {failure}")
    if user_data_convergence_failures:
        print("\n  >>> RG-10 user-data convergence evidence failure <<<")
        for failure in user_data_convergence_failures:
            print(f"      - {failure}")
    if production_distribution_failures:
        print("\n  >>> RG-14 production distribution evidence failure <<<")
        for failure in production_distribution_failures:
            print(f"      - {failure}")
    if humble_ui_failures:
        print("\n  >>> RG-11 Humble UI evidence failure <<<")
        for failure in humble_ui_failures:
            print(f"      - {failure}")
    if accessibility_evidence_failures:
        print("\n  >>> RG-12 accessibility evidence failure <<<")
        for failure in accessibility_evidence_failures:
            print(f"      - {failure}")
    if usability_evidence_failures:
        print("\n  >>> RG-13 usability evidence failure <<<")
        for failure in usability_evidence_failures:
            print(f"      - {failure}")
    if long_lived_contact_failures:
        print("\n  >>> RG-15 long-lived contact evidence failure <<<")
        for failure in long_lived_contact_failures:
            print(f"      - {failure}")
    if certification_failures:
        print("\n  >>> automated certification evidence failure <<<")
        for failure in certification_failures:
            print(f"      - {failure}")
        print("      Refresh with: just certification-evidence <E2E-main-pipeline-id>")
    if certification_summary:
        print(f"\n  Automated certification: {certification_summary['lanes']} blocking lanes, "
              f"{certification_summary['cases']} passing cases (native acceptance separate)")
    if (
        not open_hard
        and (
            not checklist_passed
            or config_failures
            or frontend_journey_failures
            or local_two_user_failures
            or ohttp_relay_two_user_failures
            or six_device_convergence_failures
            or every_linked_device_failures
            or service_boundary_privacy_failures
            or ohttp_fail_closed_failures
            or selectable_exchange_failures
            or status_failures
            or protocol_v2_evidence_failures
            or e2e_ignored_test_failures
            or core_binding_release_failures
            or user_data_convergence_failures
            or production_distribution_failures
            or humble_ui_failures
            or accessibility_evidence_failures
            or usability_evidence_failures
            or long_lived_contact_failures
            or certification_failures
        )
    ):
        print("\n  Release remains blocked by release evidence or the ship checklist.")
    elif open_hard:
        pass
    else:
        print(f"\n  All hard gates passed!")

    sys.exit(
        0
        if not open_hard
        and not open_ship
        and checklist_passed
        and not config_failures
        and not frontend_journey_failures
        and not local_two_user_failures
        and not ohttp_relay_two_user_failures
        and not six_device_convergence_failures
        and not every_linked_device_failures
        and not service_boundary_privacy_failures
        and not ohttp_fail_closed_failures
        and not selectable_exchange_failures
        and not status_failures
        and not protocol_v2_evidence_failures
        and not e2e_ignored_test_failures
        and not core_binding_release_failures
        and not user_data_convergence_failures
        and not production_distribution_failures
        and not humble_ui_failures
        and not accessibility_evidence_failures
        and not usability_evidence_failures
        and not long_lived_contact_failures
        and not certification_failures
        else 1
    )
    PYEOF
