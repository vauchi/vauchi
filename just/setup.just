# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Setup & maintenance recipes

# Verify Codex skill discovery avoids a sandbox-incompatible root symlink.
[group('tests')]
test-codex-layout:
    python3 "{{justfile_directory()}}/tests/test_codex_layout.py" "{{justfile_directory()}}"

# Verify the .claude layout gate flags real strays and only real strays.
[group('tests')]
test-claude-layout:
    python3 "{{justfile_directory()}}/tests/test_claude_layout.py" "{{justfile_directory()}}"

# Verify the utils/ layout check flags root clones, old remotes and missing clones.
[group('tests')]
test-tooling-layout:
    python3 "{{justfile_directory()}}/tests/test_tooling_layout.py" "{{justfile_directory()}}"

# Check that required tools are installed before setup
[group('setup')]
check-prerequisites:
    @source just/check-prerequisites.sh

# Clone all repos and set up workspace (run first after cloning meta-repo)
[group('setup')]
setup: check-prerequisites clone-repos && install-hooks install-mdplan setup-path-overrides
    mkdir -p tmp cache
    # themes/generated/ is gitignored; without it core bundles an empty
    # theme catalogue (private#879).
    python3 themes/scripts/generate.py >/dev/null
    @echo "Workspace ready! Run: just check"

# Sync shared infrastructure and hooks before a work session
[group('setup')]
[script]
session-init:
    set -euo pipefail

    echo "── Session init ──"
    WARN=0

    # The fetches below discard stderr: a credential helper that cannot
    # answer shows as a username prompt per private repository, or as
    # "offline?" without a terminal (private#1547).
    source scripts/scripts/for-each-repo.sh
    source just/git-credentials-lib.sh
    require_git_credentials

    # ── Workspace slot: one session per full workspace clone ──
    echo ""
    echo "── slot ──"
    source just/slot-lib.sh
    slot_acquire . || WARN=1
    slot_status . | sed 's/^/  /'
    STRAY_WORKTREES=$(slot_linked_worktrees .)
    if [[ -n "$STRAY_WORKTREES" ]]; then
        echo "  LINKED WORKTREES (slots replaced them — they may hold work; merge, then remove):"
        while read -r wt_repo wt_path wt_branch wt_dirty; do
            if [[ "$wt_dirty" == missing ]]; then
                echo "    $wt_repo ($wt_branch) $wt_path — directory gone: git -C $wt_repo worktree prune"
            else
                echo "    $wt_repo ($wt_branch) $wt_path — $wt_dirty uncommitted"
            fi
        done <<< "$STRAY_WORKTREES"
        WARN=1
    fi

    # Pull scripts repo (hooks, CI templates)
    echo ""
    echo "── scripts ──"
    if git -C scripts fetch origin main --quiet 2>/dev/null; then
        LOCAL=$(git -C scripts rev-parse HEAD 2>/dev/null)
        REMOTE=$(git -C scripts rev-parse origin/main 2>/dev/null)
        if [[ "$LOCAL" != "$REMOTE" ]]; then
            if git -C scripts merge-base --is-ancestor "$LOCAL" "$REMOTE" 2>/dev/null; then
                git -C scripts pull --ff-only origin main --quiet
                echo "  Updated to $(git -C scripts log --oneline -1)"
            else
                echo "  WARNING: scripts has local changes — skipping pull"
                WARN=1
            fi
        else
            echo "  Up to date"
        fi
    else
        echo "  WARNING: could not fetch scripts (offline?)"
        WARN=1
    fi

    # Pull root repo
    echo ""
    echo "── root ──"
    if git fetch origin main --quiet 2>/dev/null; then
        LOCAL=$(git rev-parse HEAD 2>/dev/null)
        REMOTE=$(git rev-parse origin/main 2>/dev/null)
        BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
        if [[ "$BRANCH" == "main" && "$LOCAL" != "$REMOTE" ]]; then
            if git merge-base --is-ancestor "$LOCAL" "$REMOTE" 2>/dev/null; then
                git pull --ff-only origin main --quiet
                echo "  Updated to $(git log --oneline -1)"
            else
                echo "  WARNING: root has local changes — skipping pull"
                WARN=1
            fi
        elif [[ "$BRANCH" != "main" ]]; then
            echo "  On branch $BRANCH (not main — skipping pull)"
        else
            echo "  Up to date"
        fi
    else
        echo "  WARNING: could not fetch root (offline?)"
        WARN=1
    fi

    # Before hooks and fetch, which walk the registry's directories.
    source just/renamed-repos-lib.sh
    migrate_renamed_repo_dirs . || WARN=1

    # Reinstall hooks
    echo ""
    echo "── hooks ──"
    bash scripts/install-hooks.sh 2>&1 | tail -1
    # Every harness routes through the same adapter; drift here means one
    # agent runs without a guardrail the others have (vauchi/private#1202).
    bash scripts/scripts/check-hook-parity.sh 2>&1 | sed 's/^/  /'

    # Claude config layout (.claude symlink → _private/.claude)
    echo ""
    echo "── claude config ──"
    source just/claude-layout-lib.sh
    if check_claude_layout; then
        echo "  OK: .claude → _private/.claude"
    else
        WARN=1
    fi

    # Codex config layout (.codex real dir → symlinks into _private/.codex).
    # Deliberately the opposite shape to .claude: a symlinked .codex makes
    # bubblewrap refuse to start, breaking every sandboxed Codex command.
    echo ""
    echo "── codex config ──"
    source just/codex-layout-lib.sh
    if check_codex_layout; then
        echo "  OK: .codex dir → _private/.codex entries"
    else
        WARN=1
    fi

    # Fetch all repos in parallel + prune stale refs
    echo ""
    echo "── fetch ──"
    source scripts/scripts/for-each-repo.sh
    FETCH_FAILURES=$(mktemp -d "${TMPDIR:-/tmp}/vauchi-fetch.XXXXXX")
    _fetch_repo() {
        local label="$1" dir="$2"
        if ! git -C "$dir" fetch --all --prune --quiet 2>/dev/null; then
            printf '  WARNING: could not fetch %s\n' "$label" > "$FETCH_FAILURES/${label//\//_}"
        fi
    }
    for_each_repo_parallel _fetch_repo
    if [[ -n "$(ls -A "$FETCH_FAILURES")" ]]; then
        cat "$FETCH_FAILURES"/*
        WARN=1
    else
        echo "  All repos fetched + pruned"
    fi
    rm -r "$FETCH_FAILURES"

    # Record repo HEADs for staleness check
    SESSION_HEADS=".claude/.session-heads"
    : > "$SESSION_HEADS"
    _record_head() {
        local label="$1" dir="$2"
        [[ "$dir" == "." ]] && label="root"
        local head
        head=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "unknown")
        echo "$label $head" >> "$SESSION_HEADS"
    }
    for_each_repo _record_head

    # ── Path overrides health check ──
    # Verify that local cargo invocations actually resolve vauchi-core /
    # vauchi-app / vauchi-protocol / vauchi-relay to sibling repos and
    # not to the git rev pinned in Cargo.lock. A silent miss here means
    # every "verified locally in TUI/CLI/gtk-display" claim is false.
    # See `2026-05-03-cargo-path-override-broken`.
    echo ""
    echo "── path overrides ──"
    if [[ -x scripts/scripts/path-overrides.sh ]]; then
        if ! bash scripts/scripts/path-overrides.sh check >/dev/null 2>&1; then
            echo "  WARNING: vauchi-* deps not resolving via path overrides."
            echo "  → run: just setup-path-overrides"
            WARN=1
        else
            echo "  OK: all consumers resolve vauchi-* via local paths"
        fi
        # Freshness check: surface drift between local override sources
        # (core/, relay/) and origin/main. Stale shipped APIs are how
        # "local-passes / CI-fails" silent breaks survive — the same
        # pathology that hid Wire Humble Tier 0 until cli-display/tui-display auto-vet
        # surfaced it on CI. Advisory only; show output verbatim so
        # WARN lines + recovery hints reach the developer.
        bash scripts/scripts/path-overrides.sh freshness 2>/dev/null \
            | sed 's/^/  /'
    else
        echo "  (path-overrides.sh missing — scripts/ out of date?)"
    fi

    # ── Content checkouts ──
    # Core bundles en.json and themes.json from these at build time and
    # falls back silently when they are missing, so an absent or stale copy
    # shows up only as content assertions failing deep in the test suite.
    # themes/generated/ is gitignored and was never regenerated after setup:
    # one workspace built against a month-old themes.json (private#879).
    echo ""
    echo "── content checkouts ──"
    for content_repo in locales themes; do
        if [[ ! -d "$content_repo/.git" ]]; then
            echo "  WARNING: $content_repo/ missing → git clone git@gitlab.com:vauchi/$content_repo.git"
            WARN=1
            continue
        fi
        behind=$(git -C "$content_repo" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
        if [[ "$behind" -gt 0 ]]; then
            echo "  WARNING: $content_repo is $behind commit(s) behind origin/main → git -C $content_repo pull --ff-only"
            WARN=1
        fi
    done
    if [[ -f themes/scripts/generate.py ]] && python3 themes/scripts/generate.py >/dev/null 2>&1; then
        echo "  themes/generated/ regenerated"
    else
        echo "  WARNING: themes/generated/themes.json not generated → python3 themes/scripts/generate.py"
        WARN=1
    fi

    # ── Tools and forks under utils/ (private#1034) ──
    # A slot set up before the move keeps root clones with personal remotes.
    echo ""
    echo "── utils ──"
    source just/tooling-layout-lib.sh
    if check_tooling_layout {{tooling_repos}}; then
        echo "  OK: tools under utils/ track vauchi/utils"
    else
        WARN=1
    fi

    # ── Deployed-service drift ──
    # Runs after fetch so origin/main is current. Advisory here (WARN,
    # not abort): the alarm exists because a stale docs deploy sat
    # unnoticed for 10 weeks (backlog 2026-07-10-docs-deploy-drift-alarm).
    echo ""
    echo "── deployed services ──"
    just deploy-check || WARN=1

    # ── Dashboard ──
    SI_TMP=$(mktemp -d)
    trap 'rm -rf "$SI_TMP"' EXIT

    # Open MRs (parallelize glab API calls)
    if command -v glab &>/dev/null && glab auth status &>/dev/null 2>&1; then
        source scripts/scripts/resolve-repo.sh
        _check_mrs() {
            local label="$1" dir="$2"
            [[ "$dir" == "." ]] && label="root"
            local gl_name mrs count
            gl_name=$(_dir_to_gitlab_name "$label")
            mrs=$(glab api "projects/vauchi%2F${gl_name}/merge_requests?state=opened&per_page=20" 2>/dev/null || true)
            count=$(echo "$mrs" | jq 'length' 2>/dev/null || echo "0")
            if [[ "$count" -gt 0 ]]; then
                echo "$mrs" | jq -r '.[] | (.iid | tostring) + "\t" + .title' 2>/dev/null \
                    | while IFS=$'\t' read -r iid title; do
                        echo "  $label !${iid}  ${title}" >> "$SI_TMP/mrs.txt"
                    done
            fi
        }
        for_each_repo_parallel _check_mrs
    fi

    echo ""
    echo "── dashboard ──"

    # Platform binding versions (Gate 8: frontend architecture audit 2026-03-18)
    echo ""
    echo "BINDING VERSIONS:"
    SWIFT_LATEST=""
    if [[ -d "vauchi-platform-swift" ]]; then
        # Use ls-remote to get the actual latest tag from origin, not just
        # what's reachable from the local HEAD (git describe fails when HEAD
        # is behind the latest tag).
        SWIFT_LATEST=$(git -C vauchi-platform-swift ls-remote --tags origin 2>/dev/null \
            | grep -v '\^{}' \
            | sed -n 's|.*refs/tags/v\([0-9][0-9.]*\)$|\1|p' \
            | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)
        [[ -n "$SWIFT_LATEST" ]] && SWIFT_LATEST="v$SWIFT_LATEST" || SWIFT_LATEST="?"
    fi
    IOS_PIN=""
    if [[ -f "ios/project.yml" ]]; then
        IOS_PIN=$(yq -r '.packages.VauchiPlatform.version // .packages.VauchiPlatform.from' ios/project.yml 2>/dev/null || echo "?")
        [[ "$IOS_PIN" == "null" ]] && IOS_PIN="?"
    fi
    MACOS_PIN=""
    if [[ -f "macos/project.yml" ]]; then
        MACOS_PIN=$(yq -r '.packages.VauchiPlatform.version // .packages.VauchiPlatform.from' macos/project.yml 2>/dev/null || echo "?")
        [[ "$MACOS_PIN" == "null" ]] && MACOS_PIN="?"
    fi
    ANDROID_PIN=""
    if [[ -f "android-app/app/build.gradle.kts" ]]; then
        ANDROID_PIN=$(grep 'app\.vauchi:vauchi-platform:' android-app/app/build.gradle.kts 2>/dev/null | head -1 | sed 's/.*:\([0-9].*\)".*/\1/' || echo "?")
    fi
    echo "  platform-swift latest: ${SWIFT_LATEST:-?}"
    [[ -n "$IOS_PIN" ]] && echo "  iOS pinned:           $IOS_PIN"
    [[ -n "$MACOS_PIN" ]] && echo "  macOS pinned:         $MACOS_PIN"
    [[ -n "$ANDROID_PIN" ]] && echo "  Android pinned:       $ANDROID_PIN"
    # Staleness alert: warn if any platform differs from latest
    _check_binding_drift() {
        local label="$1" pin="$2"
        if [[ -n "$SWIFT_LATEST" && -n "$pin" && "$SWIFT_LATEST" != "?" && "$pin" != "?" ]]; then
            local latest_num="${SWIFT_LATEST#v}"
            local pin_num="${pin#v}"
            if [[ "$latest_num" != "$pin_num" ]]; then
                echo "  WARNING: $label ($pin) differs from latest ($SWIFT_LATEST)"
            fi
        fi
    }
    _check_binding_drift "iOS" "$IOS_PIN"
    _check_binding_drift "macOS" "$MACOS_PIN"
    _check_binding_drift "Android" "$ANDROID_PIN"

    # Base images are pinned by digest; a pin only picks up base-OS
    # security patches when someone bumps it (vauchi/private#478).
    echo ""
    echo "BASE IMAGE PINS:"
    scripts/scripts/check-image-pins.sh . || WARN=1

    echo ""
    echo "OPEN MRs:"
    if [[ -f "$SI_TMP/mrs.txt" && -s "$SI_TMP/mrs.txt" ]]; then
        sort "$SI_TMP/mrs.txt"
    else
        echo "  (none)"
    fi
    if command -v glab &>/dev/null && glab auth status &>/dev/null 2>&1; then
        QUEUE_TURN=$(python3 just/mr-ready-queue.py --waiting 2>&1 || echo "  (ready queue unreadable)")
        if [[ -n "$QUEUE_TURN" ]]; then
            echo ""
            echo "READY QUEUE — their turn came (private#1179):"
            printf '%s\n' "$QUEUE_TURN"
        fi
    fi

    # Local branches, uncommitted changes, stashes — scan all repos in parallel
    _scan_repo_status() {
        local label="$1" d="$2"
        [[ "$d" == "." ]] && label="root"
        # Branches not on main
        local branches br age_date last_epoch now age_days marker status count scount
        branches=$(git -C "$d" branch --no-color 2>/dev/null | sed 's/^[* ]*//' | grep -v '^main$' || true)
        if [[ -n "$branches" ]]; then
            while IFS= read -r br; do
                [[ -z "$br" ]] && continue
                age_date=$(git -C "$d" log -1 --format=%ci "$br" 2>/dev/null | cut -d' ' -f1 || echo "?")
                last_epoch=$(git -C "$d" log -1 --format=%ct "$br" 2>/dev/null || echo "0")
                now=$(date +%s)
                age_days=$(( (now - last_epoch) / 86400 ))
                marker=""
                [[ "$age_days" -gt 14 ]] && marker=" STALE"
                echo "  $label ($br) last: $age_date (${age_days}d)$marker" >> "$SI_TMP/branches.txt"
            done <<< "$branches"
        fi
        # Uncommitted changes
        status=$(git -C "$d" status --porcelain 2>/dev/null || true)
        if [[ -n "$status" ]]; then
            count=$(echo "$status" | wc -l | tr -d ' ')
            echo "  $label: $count file(s) modified" >> "$SI_TMP/uncommitted.txt"
        fi
        # Gone branches (remote deleted, local has unmerged commits — forgotten MRs)
        while IFS= read -r gone_br; do
            [[ -z "$gone_br" ]] && continue
            echo "  $label ($gone_br) — remote GONE, local has unmerged commits" >> "$SI_TMP/gone.txt"
        done < <(git -C "$d" branch -vv --no-color 2>/dev/null \
            | grep ': gone\]' | sed 's/^[* ]*//' | awk '{print $1}' || true)
        # Stashes
        scount=$(git -C "$d" stash list 2>/dev/null | wc -l | tr -d ' ')
        if [[ "$scount" -gt 0 ]]; then
            echo "  $label: $scount stash(es)" >> "$SI_TMP/stashes.txt"
        fi
    }
    for_each_repo_parallel _scan_repo_status

    echo ""
    echo "LOCAL BRANCHES (not main):"
    if [[ -s "$SI_TMP/branches.txt" ]]; then
        sort "$SI_TMP/branches.txt"
    else
        echo "  (none)"
    fi

    echo ""
    echo "UNCOMMITTED:"
    if [[ -s "$SI_TMP/uncommitted.txt" ]]; then
        sort "$SI_TMP/uncommitted.txt"
        WARN=1
    else
        echo "  (none)"
    fi

    if [[ -s "$SI_TMP/gone.txt" ]]; then
        echo ""
        echo "GONE BRANCHES (remote deleted, unmerged local commits — re-push or delete):"
        sort "$SI_TMP/gone.txt"
        WARN=1
    fi

    echo ""
    echo "STASHES:"
    if [[ -s "$SI_TMP/stashes.txt" ]]; then
        sort "$SI_TMP/stashes.txt"
        WARN=1
    else
        echo "  (none)"
    fi

    # Check for stale Cargo.toml branch refs (self-healing: prevents CI
    # breakage when a feature branch is merged upstream but downstream
    # Cargo.toml still tracks the deleted branch name).
    _STALE_REFS=""
    for dir in */ utils/*/; do
        [[ -e "${dir}.git" ]] || continue
        local_branch=$(git -C "${dir%/}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
        [[ "$local_branch" == "main" ]] || continue
        cargo_file="${dir}Cargo.toml"
        [[ -f "$cargo_file" ]] || continue
        while IFS= read -r ref; do
            [[ -z "$ref" || "$ref" == "main" ]] && continue
            _STALE_REFS+="  ${dir%/}: branch = \"$ref\" (expected \"main\")\n"
            WARN=1
        done < <(taplo get -f "$cargo_file" -o json 2>/dev/null \
                 | jq -r '.. | .branch? // empty' | sort -u)
    done
    if [[ -n "$_STALE_REFS" ]]; then
        echo ""
        echo "STALE CARGO BRANCH REFS (CI may be broken):"
        printf '%b' "$_STALE_REFS"
    fi

    # Sweep stale Cargo incremental artifacts (prevents unbounded growth).
    # Two-pass strategy:
    #   1. Time-based: remove artifacts older than 2 days (keeps same-day builds fast)
    #   2. Size-based: if any target/ exceeds 20 GB, aggressively sweep to 1 day
    # This is self-healing — even without manual cleanup, targets stay bounded.
    if command -v cargo-sweep &>/dev/null; then
        echo ""
        echo "SWEEP (cargo artifacts):"
        bash just/sweep-targets.sh $(repos_by_toolchain rust) || WARN=1
    fi

    # ── Active claims (atomic locks on work items) ──
    if command -v glab &>/dev/null && glab auth status &>/dev/null 2>&1; then
        # Same id and expiry rules as `just gitlab claim` / `claims`.
        MY_SESSION=$(printf '%s' "${VAUCHI_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-$(hostname -s 2>/dev/null || hostname):${CLAUDE_PROJECT_DIR:-$(pwd)}}}" | shasum -a 256 | cut -c1-12)
        CLAIM_EXPIRY_H=4
        NOW=$(date +%s)
        CLAIMS=$(glab api "projects/vauchi%2Fprivate/repository/branches?search=claim/" 2>/dev/null \
            | tr -d '\000-\010\013-\037' \
            | jq '[.[] | {name: .name, msg: .commit.message, date: .commit.committed_date}]' 2>/dev/null \
            || echo "[]")
        ACTIVE=""
        EXPIRED=0
        while IFS= read -r b; do
            [[ -z "$b" ]] && continue
            COMMITTED=$(echo "$b" | jq -r '.date')
            COMMIT_EPOCH=$(date -j -f "%Y-%m-%dT%H:%M:%S" "${COMMITTED%%.*}" +%s 2>/dev/null \
                || date -d "${COMMITTED}" +%s 2>/dev/null || echo "0") # portable-shell-ok: BSD -j -f runs first and short-circuits on macOS; -d is the GNU fallback, and `|| echo 0` bounds a mismatch to a claim reading as expired
            AGE_H=$(( (NOW - COMMIT_EPOCH) / 3600 ))
            if [[ "$AGE_H" -ge "$CLAIM_EXPIRY_H" ]]; then
                EXPIRED=$((EXPIRED + 1))
                continue
            fi
            NAME=$(echo "$b" | jq -r '.name' | sed 's|^claim/||')
            OWNER=$(echo "$b" | jq -r '.msg // ""' | grep -oE 'session:[a-f0-9]+' | cut -d: -f2 || true)
            MARKER=""
            [[ "${OWNER:-}" == "$MY_SESSION" ]] && MARKER=" ← you"
            HOLDER=$(slot_claim_owner "$(echo "$b" | jq -r '.msg // ""')")
            ACTIVE+="  ⚡ $NAME (session:${HOLDER}${MARKER}, ${AGE_H}h)"$'\n'
        done < <(echo "$CLAIMS" | jq -c '.[]' 2>/dev/null)
        if [[ -n "$ACTIVE" ]]; then
            echo ""
            echo "ACTIVE CLAIMS (do not duplicate this work):"
            printf '%s' "$ACTIVE"
        fi
        if [[ "$EXPIRED" -gt 0 ]]; then
            echo "  ($EXPIRED expired claim(s) hidden — force-claimable; see \`just gitlab claims\`)"
        fi
    fi

    # ── Issue queue (ADR-073): the work queue lives in vauchi/private issues ──
    if command -v glab &>/dev/null && glab auth status &>/dev/null 2>&1; then
        source just/issue-lib.sh
        echo ""
        echo "── issues (vauchi/private — claim with: just gitlab claim <N>) ──"
        ISSUE_QUEUE=$(issue_queue 2>/dev/null || true)
        printf '%s\n' "${ISSUE_QUEUE:-  (no open issues)}"
    fi

    echo ""
    if [[ "$WARN" == "0" ]]; then
        echo "── Ready to work ──"
    else
        echo "── Ready to work (with warnings) ──"
    fi

# Check session readiness before ending — ensures nothing is left behind
[group('setup')]
[script]
session-end:
    set -euo pipefail
    echo "── Session end ──"
    ERRORS=0
    SE_TMP=$(mktemp -d)
    trap 'rm -rf "$SE_TMP"' EXIT

    # VGT05: claim-format check (warn-only at session end; _private CI
    # enforces). Page: _private/docs/lint-errors/vgt05-work-board-claims.md
    if [[ -x scripts/scripts/check-work-board.sh ]]; then
        scripts/scripts/check-work-board.sh || \
            echo "  WARN: work-board claim format issues (see above)"
    fi

    # VHC01: AI-harness config parity (warn at session-end; root CI enforces).
    # Page: _private/docs/lint-errors/vhc01-harness-parity.md
    if [[ -x scripts/scripts/check-harness-parity.sh ]]; then
        scripts/scripts/check-harness-parity.sh . || \
            echo "  WARN: harness config parity issues (see above)"
    fi

    # VIC01: shared .idea config hygiene (warn at session-end; root CI enforces).
    # Page: _private/docs/lint-errors/vic01-idea-config-hygiene.md
    if [[ -x scripts/scripts/check-idea-config.sh ]]; then
        scripts/scripts/check-idea-config.sh . || \
            echo "  WARN: .idea config hygiene issues (see above)"
    fi

    # VSP01: stale ci-template pins (warn at session-end; root CI enforces).
    # Page: _private/docs/lint-errors/vsp01-stale-ci-template-pin.md
    if [[ -x scripts/scripts/check-stale-ci-pin.sh ]]; then
        SE_RECENT="$SE_TMP/recent-ci-tags.txt"
        git -C scripts tag --sort=-v:refname 2>/dev/null | grep '^ci-templates-v' | head -8 > "$SE_RECENT" 2>/dev/null || true
        if [[ -s "$SE_RECENT" ]]; then
            while IFS= read -r _yaml; do
                scripts/scripts/check-stale-ci-pin.sh "$_yaml" "$SE_RECENT" "$_yaml" || \
                    echo "  WARN: stale ci-template pin in $_yaml (see above)"
            done < <(sh just/discover-ci-pipelines.sh .)
        fi
    fi

    # VFL01: flaky-quarantine SLA (warn at session-end; scheduled CI enforces).
    # Page: _private/docs/lint-errors/vfl01-flaky-sla.md
    if [[ -x scripts/scripts/check-flaky-sla.sh ]]; then
        for _repo in core cli-display tui-display e2e relay gtk-display; do
            if [[ -d "$_repo" ]]; then
                scripts/scripts/check-flaky-sla.sh "$_repo" || \
                    echo "  WARN: flaky-SLA issues in $_repo (see above)"
            fi
        done
    fi

    # Source resolve-repo for MR check (if available)
    GLAB_OK=0
    if command -v glab &>/dev/null && glab auth status &>/dev/null 2>&1; then
        source scripts/scripts/resolve-repo.sh
        GLAB_OK=1
    fi

    # Scan all repos in parallel: uncommitted, unpushed, orphan branches
    source scripts/scripts/for-each-repo.sh
    _check_session_end() {
        local label="$1" d="$2"
        [[ "$d" == "." ]] && label="root"
        # Uncommitted changes
        local status branch ahead gl_name mr_count
        status=$(git -C "$d" status --porcelain 2>/dev/null || true)
        if [[ -n "$status" ]]; then
            # Path-override churn (fenced Cargo.toml + lock rewrite) is
            # documented persistent local-dev state — the pre-commit hook
            # refuses to commit it, so demanding a clean tree here only
            # trains bypasses (see 2026-06-11-session-end-override-false-
            # positives). Content-verified by the filter; missing filter
            # falls back to strict.
            if scripts/scripts/override-only-changes.sh "$d" >/dev/null 2>&1; then
                echo "  $label: path-override churn only (local-dev state, not committable)" >> "$SE_TMP/override-only.txt"
            else
                {
                    echo "  ERROR: $label has uncommitted changes"
                    git -C "$d" status --short 2>/dev/null | while IFS= read -r line; do echo "    $line"; done
                } >> "$SE_TMP/uncommitted.txt"
            fi
        fi
        # Unpushed commits
        branch=$(git -C "$d" branch --show-current 2>/dev/null)
        if [[ -n "$branch" ]]; then
            ahead=$(git -C "$d" rev-list --count "@{u}..HEAD" 2>/dev/null || echo "0")
            if [[ "$ahead" -gt 0 ]]; then
                echo "  ERROR: $label ($branch) has $ahead unpushed commit(s)" >> "$SE_TMP/unpushed.txt"
            fi
        fi
        # Branches without MRs
        if [[ "$GLAB_OK" == "1" && "$branch" != "main" && -n "$branch" ]]; then
            gl_name=$(_dir_to_gitlab_name "$label")
            mr_count=$(glab api "projects/vauchi%2F${gl_name}/merge_requests?state=opened&source_branch=${branch}&per_page=1" 2>/dev/null \
                | jq 'length' 2>/dev/null || echo "0")
            if [[ "$mr_count" == "0" ]]; then
                echo "  WARN: $label ($branch) has no open MR" >> "$SE_TMP/orphan.txt"
            fi
        fi
    }
    for_each_repo_parallel _check_session_end

    echo ""
    echo "── uncommitted changes ──"
    if [[ -s "$SE_TMP/uncommitted.txt" ]]; then
        cat "$SE_TMP/uncommitted.txt"
        ERRORS=1
    else
        echo "  All clean"
    fi
    if [[ -s "$SE_TMP/override-only.txt" ]]; then
        sort "$SE_TMP/override-only.txt"
    fi

    echo ""
    echo "── unpushed commits ──"
    if [[ -s "$SE_TMP/unpushed.txt" ]]; then
        sort "$SE_TMP/unpushed.txt"
        ERRORS=1
    else
        echo "  All pushed"
    fi

    echo ""
    echo "── branches without MRs ──"
    if [[ -s "$SE_TMP/orphan.txt" ]]; then
        sort "$SE_TMP/orphan.txt"
    else
        echo "  All branches have MRs (or on main)"
    fi

    # Process session error log (from hooks that blocked)
    echo ""
    echo "── hook errors this session ──"
    SESSION_LOG=".claude/.session-errors"
    # Read before the block below deletes the log; printed further down.
    # Each line is parsed as JSON, so spacing does not matter, a malformed
    # line is skipped, and a phrase inside another entry is not a spawn.
    SPAWN_AGENTS=$(jq -rR 'fromjson? | select(type == "object" and .category == "subagent-spawn")
        | (.agent // "unknown") | tostring | gsub("[\r\n]"; " ")' "$SESSION_LOG" 2>/dev/null || true)
    if [[ -f "$SESSION_LOG" && -s "$SESSION_LOG" ]]; then
        TOTAL=$(wc -l < "$SESSION_LOG" | tr -d ' ')
        echo "  $TOTAL hook block(s) recorded:"

        # Summarize by category. `jq -R 'fromjson?'` skips malformed lines
        # silently so one bad entry can't kill the whole pipeline under
        # `set -euo pipefail` and leave the log uncleared next session.
        # `|| true` on each sub-pipeline guards the same failure path.
        (jq -rR 'fromjson? | .category' "$SESSION_LOG" 2>/dev/null \
            | sort | uniq -c | sort -rn \
            | while read -r count cat; do echo "    $count × $cat"; done) || true

        # Append to durable ledger (one JSONL file, append-only).
        # Malformed lines are appended verbatim — the ledger is for forensics,
        # not programmatic reads.
        LEDGER="_private/docs/reference/error-ledger.jsonl"
        if [[ -d "_private/docs/reference" ]]; then
            cat "$SESSION_LOG" >> "$LEDGER"
            echo "  → appended to $LEDGER"
        fi

        # Check for emerging patterns (3+ same category = system problem).
        # The ledger is append-only — cumulative counts grow forever, so a
        # bare "14071 occurrences" tells you nothing about whether the hook
        # is working. Cross-reference each category against installed hooks
        # and add today's count: trajectory > tally. Categories without a
        # hook still get the "consider a hook fix" warning.
        if [[ -f "$LEDGER" ]]; then
            echo ""
            echo "── pattern detection (all sessions) ──"

            # Category → hook filename. Empty means no hook is installed
            # for that pattern yet (the 3-strike warning still fires).
            _hook_for_category() {
                case "$1" in
                    excessive-reread) echo "pretool-read-cap.sh" ;;
                    excessive-reedit) echo "pretool-edit-cap.sh" ;;
                    wrong-tool)       echo "check-bash-grep.sh" ;;
                    cwd-drift|cwd-drift-autofix) echo "check-cd-git.sh" ;;
                    markdownlint)     echo "post-edit.sh" ;;
                    read-nudge)       echo "pre-read-nudge.sh" ;;
                    raw-cargo|raw-glab|raw-mv-archive) echo "check-use-just.sh" ;;
                    *) echo "" ;;
                esac
            }

            PATTERNS=$(jq -rR 'fromjson? | select(.category != null) | .category' "$LEDGER" 2>/dev/null \
                | sort | uniq -c | sort -rn | head -5 || true)
            echo "$PATTERNS" | while read -r count cat; do
                if [[ -z "$count" || -z "$cat" ]]; then continue; fi
                today=0
                if [[ -f "$SESSION_LOG" ]]; then
                    today=$(jq -rR --arg c "$cat" \
                        'fromjson? | select(.category == $c) | 1' \
                        "$SESSION_LOG" 2>/dev/null | wc -l | tr -d ' ')
                fi
                hook=$(_hook_for_category "$cat")
                if [[ -n "$hook" && -f ".claude/hooks/$hook" ]]; then
                    echo "  • $cat ($count cumulative, $today today) — hook active: $hook"
                elif [[ "$count" -ge 3 ]] 2>/dev/null; then
                    echo "  ⚠ $cat ($count cumulative, $today today) — consider a hook fix (3-strike rule)"
                else
                    echo "    $cat ($count cumulative, $today today)"
                fi
            done
        fi

        # Clear session logs — must always run so a malformed line in one
        # session doesn't lock the log forever.
        rm -f "$SESSION_LOG"
        rm -f ".claude/.session-reads"
        rm -f ".claude/.session-edits"
        rm -f ".claude/.session-reads-meta"
        rm -f ".claude/.session-cd-noted"
    else
        echo "  No hook blocks recorded"
    fi

    # ── Work board claim check ──
    # Only `- [ ]` / `- [x]` items count as claims. Prose like
    # "(none — ...)" inside the In Progress section is a status comment
    # written by maintainers and must NOT be reported as an active claim.
    echo ""
    echo "── work board claims ──"
    BOARD="_private/docs/work-board.md"
    if [[ -f "$BOARD" ]]; then
        IN_PROGRESS=$(sed -n '/^## In Progress$/,/^## /p' "$BOARD" \
            | grep -E '^- \[[ x]\]' || true)
        if [[ -n "$IN_PROGRESS" ]]; then
            echo "  Items still In Progress on the board:"
            echo "$IN_PROGRESS" | while IFS= read -r line; do
                echo "    $line"
            done
            echo "  → Release or move them before ending session"
        else
            echo "  No In Progress items on the legacy board"
        fi
    fi

    # ADR-073 claims live on GitLab issue/<N> branches, not the board above,
    # which reported "No active claims" while claims were still held (#415).
    # A claim may outlive a session (MR in review), so this warns, not blocks.
    echo ""
    echo "── issue claims held by this session ──"
    if HELD=$( (source just/slot-lib.sh && source just/issue-lib.sh && issue_session_claims) ); then
        if [[ -n "$HELD" ]]; then
            echo "  Still claimed: $(printf '#%s ' $HELD)"
            echo "  → just gitlab release <N> when done, or leave claimed for a handoff"
        else
            echo "  None"
        fi
    else
        echo "  WARN: could not query GitLab claims"
    fi

    # ── Doc staleness check ──
    echo ""
    echo "── doc staleness check ──"
    SESSION_HEADS=".claude/.session-heads"
    if [[ -f "$SESSION_HEADS" ]]; then
        CHANGED_REPOS=""
        while IFS=' ' read -r label old_head; do
            [[ "$label" == "root" ]] && dir="." || dir="$label"
            [[ -d "$dir/.git" ]] || continue
            new_head=$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo "unknown")
            if [[ "$old_head" != "$new_head" ]]; then
                CHANGED_REPOS="$CHANGED_REPOS $label"
            fi
        done < "$SESSION_HEADS"

        if [[ -n "$CHANGED_REPOS" ]]; then
            echo "  Changed repos:$CHANGED_REPOS"
            MATCHES=""
            for repo in $CHANGED_REPOS; do
                [[ "$repo" == "root" || "$repo" == "_private" ]] && continue
                while IFS= read -r f; do
                    MATCHES="$MATCHES  $f (references $repo/)\n"
                done < <(grep -rl "${repo}/" \
                    _private/docs/backlog/*/README.md \
                    _private/docs/problems/*/README.md \
                    _private/docs/planning/todo/*.md 2>/dev/null \
                    | grep -v '/done/' \
                    | head -5)
            done
            if [[ -n "$MATCHES" ]]; then
                echo "  Docs referencing changed repos — review for staleness:"
                printf '%b' "$MATCHES" | head -10
            else
                echo "  No matching docs found"
            fi
        else
            echo "  No repos changed this session"
        fi
    else
        echo "  (no session heads — run session-init first)"
    fi

    # ── Disk pressure ──
    # Warn at >=90% — past that, agents start hitting "disk full" writing
    # to /tmp and Xcode/SPM rebuilds get unpredictable. Survey + reclaim
    # via `just disk` / `just disk-clean`.
    echo ""
    echo "── disk pressure ──"
    USE_PCT=$(df -P . 2>/dev/null | awk 'NR==2 {gsub("%",""); print $5}')
    if [[ -z "${USE_PCT:-}" ]]; then
        echo "  (could not read disk usage)"
    elif [[ "$USE_PCT" -ge 90 ]] 2>/dev/null; then
        AVAIL=$(df -h . 2>/dev/null | awk 'NR==2 {print $4}')
        echo "  WARN: workspace filesystem ${USE_PCT}% full (${AVAIL} free)"
        echo "  → \`just disk\` to survey; \`just disk-clean --stale-incremental\`"
        echo "    reclaims stale Rust build caches in this slot (dry-run first)"
    else
        echo "  ${USE_PCT}% used (OK)"
    fi

    # ── Backlog review ──
    # Advisory count of backlog items. Staleness is checked by drift detection.
    echo ""
    echo "── backlog ──"
    BACKLOG_COUNT=$(find _private/docs/backlog -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
    echo "  $BACKLOG_COUNT problem records in backlog"

    # ── Intake backlog ──
    # CLAUDE.md alert threshold: 5+ problems in intake. Advisory, not an
    # ERRORS gate — gating session exit on triage debt would only train
    # ignoring the gate. Matches table (| **Status** | intake |), heading
    # (## Status: intake), and bold-colon (**Status**: intake) forms.
    echo ""
    echo "── intake backlog ──"
    INTAKE_COUNT=$( (grep -liE '^(\| *)?(#+ *)?(\*\*)?status(\*\*)? *[|:] *`?intake' \
        _private/docs/problems/*/README.md 2>/dev/null || true) | wc -l | tr -d ' ')
    if [[ "$INTAKE_COUNT" -ge 5 ]]; then
        echo "  $INTAKE_COUNT problem records in intake (alert threshold: 5)"
        echo "  → triage into a lifecycle phase, defer, or reject"
    else
        echo "  OK ($INTAKE_COUNT in intake)"
    fi

    # ── Work board size ──
    # Advisory. 1200-line threshold calibrated to the 941-line live floor
    # measured 2026-06-11 after the first Done-section archive pass.
    echo ""
    echo "── work board size ──"
    BOARD_LINES=$(wc -l < "$BOARD" 2>/dev/null || echo 0)
    if [[ "$BOARD_LINES" -gt 1200 ]]; then
        echo "  work-board.md: ${BOARD_LINES} lines (>1200)"
        echo "  → archive old '## Done' entries to work-board-archive.md"
    else
        echo "  OK (${BOARD_LINES} lines)"
    fi

    # ── Claude config layout ──
    echo ""
    echo "── claude config layout ──"
    source just/claude-layout-lib.sh
    if check_claude_layout; then
        echo "  OK: .claude → _private/.claude, no strays"
    else
        ERRORS=1
    fi

    # ── Codex config layout ──
    # Gates the shape, not just the contents: a session that left .codex as a
    # symlink hands the next Codex run a sandbox that cannot start at all.
    echo ""
    echo "── codex config layout ──"
    source just/codex-layout-lib.sh
    if check_codex_layout; then
        echo "  OK: .codex dir → _private/.codex entries, no strays"
    else
        ERRORS=1
    fi

    # ── CLAUDE.md ↔ .claude/docs consistency ──
    # Replaces the retired root-repo CI job lint:claude-md: root CI
    # checkouts no longer contain .claude (it lives in _private), so
    # the workspace — the only place both sides exist — runs the check.
    echo ""
    echo "── claude-md references ──"
    if CMD_OUT=$(./scripts/scripts/check-claude-md.sh 2>&1); then
        echo "  OK"
    else
        echo "$CMD_OUT" | sed 's/^/  /' | head -20
        ERRORS=1
    fi

    # ── subagent-spawn signal (observe-only, never an error) ──
    # Subagent tokens are the top cost driver yet invisible per session
    # (log-subagent-spawn.sh tallies them). Surface the count so a heavy
    # session is noticed live; weekly cost trend is `just token-report`.
    # The agents were read before the hook-errors block deleted the log.
    # awk keeps the top six and reads to the end, so no stage of the pipe
    # is cut off early (SIGPIPE under pipefail); `|| true` keeps the report
    # from ever stopping session-end.
    if [[ -n "$SPAWN_AGENTS" ]]; then
        SPAWNS=$(printf '%s\n' "$SPAWN_AGENTS" | wc -l | tr -d ' ')
        echo ""
        echo "── subagent spawns this session: $SPAWNS ──"
        printf '%s\n' "$SPAWN_AGENTS" | sort | uniq -c | sort -rn \
            | awk 'NR <= 6 { n = $1; sub(/^ *[0-9]+ /, ""); print "    " n "  " $0 }' || true
        echo "  Heavy? Check per-week cost with: just token-report"
    fi

    # ── intervention ledger (observe-only; meta-churn direction 0) ──
    # Evidence base ranking the 2026-07-21 audit records:
    # _private/docs/backlog/2026-07-21-process-meta-churn-ratio.md
    IL="_private/docs/intervention-ledger.md"
    if [[ -f "$IL" ]]; then
        # macOS vs GNU date: probe the BSD form first (BSD date silently
        # misreads -d as a DST flag instead of erroring).
        if date -v-7d >/dev/null 2>&1; then
            WEEK_AGO=$(date -v-7d +%F)
        else
            WEEK_AGO=$(date -d '7 days ago' +%F) # portable-shell-ok: GNU branch of a probed BSD/GNU switch
        fi
        N7=$(awk -v w="$WEEK_AGO" '/^- 20[0-9][0-9]-/{if ($2 >= w) n++} END{print n+0}' "$IL")
        echo ""
        echo "── intervention ledger: $N7 entries in last 7 days ──"
        echo "  Maintainer interruptions beyond normal feature work this"
        echo "  session? Append one line each, no quotes needed:"
        echo "    just ledger <fanout|vet|gate|infra|handback|other>"
        echo "         <lt5m|5-30m|gt30m> <authoring|retry|review|wait>"
        echo "         <prevented-defect|mechanical|false-positive>"
        echo "         <unverified-claim|stale-state|consequence|style> [note...]"
    fi

    # ── linked worktrees: slots replaced them, and work in one is invisible
    # to the uncommitted/unpushed checks above ──
    source just/slot-lib.sh
    echo ""
    echo "── linked worktrees ──"
    STRAY_WORKTREES=$(slot_linked_worktrees .)
    if [[ -z "$STRAY_WORKTREES" ]]; then
        echo "  None"
    else
        while read -r wt_repo wt_path wt_branch wt_dirty; do
            if [[ "$wt_dirty" == missing ]]; then
                echo "  WARN: $wt_repo ($wt_branch) at $wt_path — directory gone: git -C $wt_repo worktree prune"
            elif [[ "$wt_dirty" -gt 0 ]]; then
                echo "  ERROR: $wt_repo ($wt_branch) at $wt_path has $wt_dirty uncommitted file(s)"
                ERRORS=1
            else
                echo "  WARN: $wt_repo ($wt_branch) at $wt_path — git -C $wt_repo worktree remove $wt_path"
            fi
        done <<< "$STRAY_WORKTREES"
    fi

    # ── workflow accuracy: the four numbers behind the 2026-07-21 record ──
    # (problems/2026-07-21-process-meta-churn-ratio). Observe-only here;
    # the WIP ratchet and evidence gates enforce in check-problem-records.
    if [[ -x scripts/scripts/workflow-accuracy-metrics.sh ]]; then
        echo ""
        scripts/scripts/workflow-accuracy-metrics.sh --days 30 || \
            echo "  WARN: workflow-accuracy metrics failed (see above)"
    fi
    # ── the cost beside the four numbers (vauchi/private#1198) ──
    if [[ -f scripts/scripts/token-report.py ]]; then
        python3 scripts/scripts/token-report.py brief 2>/dev/null || \
            echo "  cost per commit (k-units): n/a (token-report failed)"
    fi

    echo ""
    if [[ "$ERRORS" -gt 0 ]]; then
        echo "── Session end: ISSUES FOUND ──"
        echo "Fix before ending session:"
        echo "  Uncommitted changes → just git wip"
        echo "  Unpushed commits   → just git push-all"
        echo "  No MR              → just gitlab mr-create <repo>"
        exit 1
    else
        source just/slot-lib.sh
        slot_release .
        echo "── Session end: all clear ──"
    fi

# Append one line to the maintainer intervention ledger
# (_private/docs/intervention-ledger.md) — the evidence base for
# _private/docs/backlog/2026-07-21-process-meta-churn-ratio.md
# (direction 0). Note words need no quotes:
#   just ledger vet 5-30m retry mechanical exemption resync flapped
[group('setup')]
[script]
[positional-arguments]
ledger area bucket kind outcome defect_class *note:
    set -euo pipefail
    # Arguments arrive as "$@", never pasted into this source: a note with
    # backticks or a quote ran as shell or ended the string (#679).
    AREA="$1" BUCKET="$2" KIND="$3" OUTCOME="$4" DEFECT_CLASS="$5"
    shift 5
    NOTE="$*"
    LEDGER="_private/docs/intervention-ledger.md"
    case "$AREA" in fanout|vet|gate|infra|handback|other) ;; *)
        echo "area must be: fanout|vet|gate|infra|handback|other"; exit 1 ;; esac
    case "$BUCKET" in lt5m|5-30m|gt30m) ;; *)
        echo "bucket must be: lt5m|5-30m|gt30m"; exit 1 ;; esac
    case "$KIND" in authoring|retry|review|wait) ;; *)
        echo "kind must be: authoring|retry|review|wait"; exit 1 ;; esac
    case "$OUTCOME" in prevented-defect|mechanical|false-positive) ;; *)
        echo "outcome must be: prevented-defect|mechanical|false-positive"
        exit 1 ;; esac
    # Recorded at capture time on purpose. The first four-week window was
    # classified afterwards by reading truncated free-text notes, and that
    # guess carried the direction-0 conclusion with nobody checking it.
    case "$DEFECT_CLASS" in \
        unverified-claim|stale-state|consequence|style) ;; *)
        echo "defect-class must be: unverified-claim|stale-state|consequence|style"
        exit 1 ;; esac
    if [[ ! -f "$LEDGER" ]]; then
        echo "missing $LEDGER — merge the _private ledger MR first"
        exit 1
    fi
    LINE="- $(date +%F) | $AREA | $BUCKET | $KIND"
    LINE="$LINE | $OUTCOME | \`$DEFECT_CLASS\`"
    if [[ -n "$NOTE" ]]; then
        LINE="$LINE | $NOTE"
    fi
    # The gate is _private/scripts/markdownlint-rule-line-length.js, not MD013
    # (which is set to 999 here — checking only that would have been wrong).
    # The custom rule caps a line at 80 but exempts backtick spans entirely,
    # which is why defect-class is emitted as code: it costs the note budget
    # nothing. Measure the line the way the rule does, with the span removed.
    MEASURED="${LINE/\`$DEFECT_CLASS\`/}"
    if [[ "${#MEASURED}" -gt 80 ]]; then
        echo "entry is ${#MEASURED} chars excluding backticks (>80) — shorten the note"
        exit 1
    fi
    # MD022/MD032: first entry needs a blank line after "## Entries"
    # (formatters strip a pre-seeded trailing blank, so ensure it here).
    if [[ "$(tail -n 1 "$LEDGER")" == "## Entries" ]]; then
        printf '\n' >> "$LEDGER"
    fi
    printf '%s\n' "$LINE" >> "$LEDGER"
    echo "appended: $LINE"
    echo "commit it with the session's _private doc updates"

# Generate a draft PreToolUse hook from observed patterns in
# .claude/.session-errors. Use after session-end flags a category
# under the 3-strike rule.
[group('setup')]
gen-hook-from-pattern category="" force="":
    @bash scripts/scripts/gen-hook-from-pattern.sh {{category}} {{force}}

# Weekly Claude Code cost-vs-output report: joins session-transcript token
# usage (incl. subagents) with git commits/lines to show cost-per-commit and
# subagent% trend. Answers "more tokens for fewer results?" empirically.
# Optional args: <workspace_root> <project_match> (both auto-detected).
[group('setup')]
[positional-arguments]
token-report *args:
    @python3 scripts/scripts/token-report.py "$@"

# Run the token-report script tests
[group('tests')]
token-report-test scripts_root="scripts":
    #!/usr/bin/env bash
    set -euo pipefail
    tests=("{{ scripts_root }}"/scripts/tests/token-report-*.test.py)
    if [[ ! -e "${tests[0]}" ]]; then
        echo "ERROR: no token-report tests under {{ scripts_root }}/scripts/tests" >&2
        exit 1
    fi
    for test_file in "${tests[@]}"; do
        python3 "$test_file"
    done

# Run the session-efficiency analyzer tests
[group('tests')]
session-efficiency-test private_root="_private":
    #!/usr/bin/env bash
    set -euo pipefail
    tests=("{{ private_root }}"/scripts/tests/session-efficiency-*.test.py)
    if [[ ! -e "${tests[0]}" ]]; then
        echo "ERROR: no session-efficiency tests under {{ private_root }}/scripts/tests" >&2
        exit 1
    fi
    for test_file in "${tests[@]}"; do
        python3 "$test_file"
    done

# Report agent session efficiency from session logs
[group('reports')]
session-efficiency-report private_root="_private":
    @python3 "{{ private_root }}/scripts/session_efficiency_analyzer.py"

# Report hooks present in one agent harness's hook dir but not the other
# (.claude/hooks vs .kimi-code/hooks). Catches a guardrail added to one
# harness but never mirrored. --strict exits 1 on drift (for gating).
[group('setup')]
[positional-arguments]
check-hook-parity *args:
    @bash scripts/scripts/check-hook-parity.sh "$@"

# Install development dependencies (macOS via Homebrew + Cargo)
[group('setup')]
[script]
install-dev-deps:
    set -e

    echo "── Installing development dependencies ──"
    echo ""

    # ── Homebrew packages ──────────────────────────────────────────
    echo "── Homebrew packages ──"
    brew_pkgs=(just node)
    for pkg in "${brew_pkgs[@]}"; do
        if brew list "$pkg" &>/dev/null; then
            echo "  $pkg (already installed)"
        else
            echo "  Installing $pkg..."
            brew install "$pkg"
        fi
    done
    echo ""

    # ── Rust toolchain ─────────────────────────────────────────────
    echo "── Rust toolchain ──"
    if command -v rustup &>/dev/null; then
        echo "  rustup (already installed)"
        echo "  Ensuring llvm-tools-preview component..."
        rustup component add llvm-tools-preview
    else
        echo "  Installing rustup..."
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
        source "$HOME/.cargo/env"
        rustup component add llvm-tools-preview
    fi
    echo ""

    # ── cargo-binstall (pre-built binary installer) ─────────────────
    echo "── cargo-binstall ──"
    if command -v cargo-binstall &>/dev/null; then
        echo "  cargo-binstall (already installed)"
    else
        echo "  Installing cargo-binstall..."
        curl -L --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh | bash
    fi
    echo ""

    # ── Cargo tools (via binstall for speed) ─────────────────────────
    echo "── Cargo tools ──"
    # cargo-nextest is required, not optional: `just test-name` / `just test-file`
    # and the coverage recipes in perf.just invoke `cargo nextest` directly, and
    # `just test` silently falls back to the slower `cargo test` without it.
    cargo_tools=(cargo-nextest cargo-watch cargo-audit cargo-deny cargo-llvm-cov sccache cargo-duplicates cargo-bloat cargo-sweep typos-cli)
    for tool in "${cargo_tools[@]}"; do
        bin_name="$tool"
        if cargo install --list | grep -q "^${tool} "; then
            echo "  $tool (already installed)"
        else
            echo "  Installing $tool..."
            cargo binstall "$tool" --no-confirm 2>/dev/null || cargo install "$tool"
        fi
    done
    echo ""

    # ── npm global tools ────────────────────────────────────────────
    echo "── npm global tools ──"
    npm_tools=(markdownlint-cli)
    for tool in "${npm_tools[@]}"; do
        # npm ls -g exits non-zero if not found
        if npm ls -g "$tool" &>/dev/null; then
            echo "  $tool (already installed)"
        else
            echo "  Installing $tool..."
            npm i -g "$tool"
        fi
    done
    echo ""

    # ── REUSE (SPDX header compliance) ──────────────────────────────
    echo "── REUSE tool ──"
    if command -v reuse &>/dev/null; then
        echo "  reuse (already installed)"
    else
        echo "  Installing reuse..."
        if command -v pipx &>/dev/null; then
            pipx install reuse
        elif command -v brew &>/dev/null; then
            brew install reuse
        elif command -v pip3 &>/dev/null; then
            pip3 install --user reuse
        else
            echo "  SKIP: no pipx/brew/pip3 — install manually: pipx install reuse"
        fi
    fi
    echo ""

    # ── iOS targets (macOS only) ───────────────────────────────────
    echo "── iOS Rust targets ──"
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
    echo ""

    # ── Android targets (optional, skip if no NDK) ─────────────────
    echo "── Android Rust targets ──"
    rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android i686-linux-android
    echo ""

    echo "── Done ──"
    echo ""
    echo "Optional (install manually if needed):"
    echo "  brew install kamal              # Relay deployment"
    echo "  brew install --cask android-studio  # Android SDK + emulator"
    echo ""
    echo "Next: just setup && just check"

# Configure sccache + mold for faster Rust builds (idempotent)
[group('setup')]
[script]
setup-fast-builds:
    set -euo pipefail

    CARGO_CONFIG="$HOME/.cargo/config.toml"
    CHANGED=0

    echo "── Configuring fast Rust builds ──"
    echo ""

    # Ensure file exists
    touch "$CARGO_CONFIG"

    # ── sccache ──────────────────────────────────────────────────────
    if command -v sccache &>/dev/null; then
        SCCACHE_PATH=$(command -v sccache)
        if grep -q 'rustc-wrapper' "$CARGO_CONFIG" 2>/dev/null; then
            echo "  sccache: already configured"
        else
            echo "" >> "$CARGO_CONFIG"
            echo "[build]" >> "$CARGO_CONFIG"
            echo "rustc-wrapper = \"$SCCACHE_PATH\"" >> "$CARGO_CONFIG"
            echo "  sccache: configured ($SCCACHE_PATH)"
            CHANGED=1
        fi
    else
        echo "  sccache: not installed (install with: cargo install sccache)"
    fi

    # ── mold linker ──────────────────────────────────────────────────
    if command -v mold &>/dev/null; then
        MOLD_PATH=$(command -v mold)
        case "$(uname -s)-$(uname -m)" in
            Linux-x86_64)  TARGET_KEY="x86_64-unknown-linux-gnu" ;;
            Linux-aarch64) TARGET_KEY="aarch64-unknown-linux-gnu" ;;
            Darwin-arm64)  TARGET_KEY="aarch64-apple-darwin" ;;
            Darwin-x86_64) TARGET_KEY="x86_64-apple-darwin" ;;
            *)             TARGET_KEY="" ;;
        esac
        if [[ -z "$TARGET_KEY" ]]; then
            echo "  mold: unsupported platform ($(uname -s)-$(uname -m))"
        elif grep -q "$TARGET_KEY" "$CARGO_CONFIG" 2>/dev/null; then
            echo "  mold: already configured ($TARGET_KEY)"
        else
            echo "" >> "$CARGO_CONFIG"
            echo "[target.$TARGET_KEY]" >> "$CARGO_CONFIG"
            echo "linker = \"clang\"" >> "$CARGO_CONFIG"
            echo "rustflags = [\"-C\", \"link-arg=-fuse-ld=$MOLD_PATH\"]" >> "$CARGO_CONFIG"
            echo "  mold: configured for $TARGET_KEY ($MOLD_PATH)"
            CHANGED=1
        fi
    else
        echo "  mold: not installed"
        case "$(uname)" in
            Linux)  echo "         install with: sudo pacman -S mold  (or apt install mold)" ;;
            Darwin) echo "         install with: brew install mold" ;;
        esac
    fi

    echo ""
    if [[ "$CHANGED" == "1" ]]; then
        echo "Updated $CARGO_CONFIG"
        echo ""
        echo "Current config:"
        cat "$CARGO_CONFIG"
    else
        echo "No changes needed."
    fi

# Install shell completions for just (bash + zsh by default)
# Usage: just setup-completion [bash|zsh]
[group('setup')]
[script]
setup-completion shell="":
    set -euo pipefail

    install_bash() {
        local dir="$HOME/.local/share/bash-completion/completions"
        mkdir -p "$dir"
        just --completions bash > "$dir/just"
        echo "  bash: $dir/just"
    }

    install_zsh() {
        local dir="$HOME/.zfunc"
        mkdir -p "$dir"
        just --completions zsh > "$dir/_just"
        echo "  zsh:  $dir/_just"

        if [[ -f "$HOME/.zshrc" ]]; then
            if grep -qE 'fpath.*\.zfunc' "$HOME/.zshrc"; then
                echo "  zsh:  ~/.zfunc already in fpath"
            else
                local tmp
                tmp=$(mktemp)
                if grep -q 'compinit' "$HOME/.zshrc"; then
                    awk '/compinit/ && !inserted { print "fpath+=(~/.zfunc)"; inserted=1 } { print }' \
                        "$HOME/.zshrc" > "$tmp"
                else
                    cp "$HOME/.zshrc" "$tmp"
                    echo 'fpath+=(~/.zfunc)' >> "$tmp"
                fi
                mv "$tmp" "$HOME/.zshrc"
                echo "  zsh:  added ~/.zfunc to fpath in ~/.zshrc"
            fi
        fi
    }

    echo "── Installing just shell completions ──"
    if [[ -z "{{shell}}" || "{{shell}}" == "bash" ]]; then
        install_bash
    fi
    if [[ -z "{{shell}}" || "{{shell}}" == "zsh" ]]; then
        install_zsh
    fi
    echo "── Done ──"
    echo "Reload your shell or start a new terminal to use completions."

# Inject `[patch]` blocks into each consumer repo's `Cargo.toml` so
# local cargo invocations resolve `vauchi-core` / `vauchi-app` /
# `vauchi-protocol` / `vauchi-relay` to the sibling clones rather than
# the git URL pinned in `Cargo.lock`.
#
# Why Cargo.toml and not `.cargo/config.toml`?
# Modern cargo only honours `[patch.<source>]` in `Cargo.toml`. The
# previous version of this recipe wrote to `.cargo/config.toml`, which
# cargo silently ignores — local "verified in TUI" claims have been
# false since the recipe was first written. See problem record
# `2026-05-03-cargo-path-override-broken`.
#
# Cargo.toml is tracked, so each block is fenced with sentinel lines:
#
#     # >>> setup-path-overrides BEGIN — DO NOT COMMIT
#     [patch.'https://gitlab.com/vauchi/core.git']
#     vauchi-core = { path = "../core/vauchi-core" }
#     # <<< setup-path-overrides END
#
# A pre-commit hook (`scripts/hooks/pre-commit`) blocks any commit that
# stages a Cargo.toml still carrying the fence. `just clean-path-overrides`
# strips it. `just check-path-overrides` verifies cargo actually picked
# up the patch.
#
# Run after `just setup` or when switching branches that changed core APIs.
[group('setup')]
[script]
setup-path-overrides:
    set -euo pipefail
    bash scripts/scripts/path-overrides.sh apply

# Strip the `# >>> setup-path-overrides BEGIN` fenced block from every
# consumer Cargo.toml. Run before committing if a stage trips the
# pre-commit hook, or on branch switch when you want a clean tree.
[group('setup')]
[script]
clean-path-overrides:
    set -euo pipefail
    bash scripts/scripts/path-overrides.sh clean

# Verify that `cargo metadata` resolves `vauchi-core` / `vauchi-app` /
# `vauchi-protocol` / `vauchi-relay` to local paths, not git URLs.
# Failing means `setup-path-overrides` either didn't run or was
# stripped — the local TUI/CLI/gtk-display/relay/e2e are running against
# whatever git rev `Cargo.lock` is pinned to, not your local edits.
[group('setup')]
[script]
check-path-overrides:
    set -euo pipefail
    bash scripts/scripts/path-overrides.sh check

# Create a Vauchi project, or verify an existing one without changing it
# Usage: just create-repo apple-display --description "Shared SwiftUI display"
[group('setup')]
[script]
[positional-arguments]
create-repo name *args:
    python3 scripts/scripts/create-repo.py "$@"

# Clone all repositories
[private]
[script]
clone-repos:
    set -e
    # A slot from before a rename holds the old directory; cloning the new
    # name beside it would leave two checkouts.
    source just/renamed-repos-lib.sh
    migrate_renamed_repo_dirs .
    # Fresh meta-repo clones need the query helper before reading the
    # registry. This single bootstrap dependency owns the shared helpers.
    if [[ ! -d scripts ]]; then
        git clone "{{gitlab_base}}/scripts.git" scripts
    fi
    # A registry failure must not be reported as a successful empty setup.
    PUBLIC_REPOS=$(python3 scripts/scripts/lib/repo-registry.py public)
    TOOLING_REPOS=$(python3 scripts/scripts/lib/repo-registry.py tooling-clones)
    FAILED=0
    echo "Cloning public repositories..."
    for repo in $PUBLIC_REPOS; do
        if [[ -d "$repo" ]]; then
            echo "  $repo (exists)"
        else
            if git clone "{{gitlab_base}}/$repo.git" "$repo" 2>/dev/null; then
                echo "  $repo (cloned)"
            else
                echo "  ERROR: $repo clone failed" >&2
                FAILED=1
            fi
        fi
    done
    echo "Cloning private repository..."
    if [[ -d "_private" ]]; then
        echo "  _private (exists)"
    else
        if git clone "{{gitlab_base}}/{{private_repo}}.git" "_private" 2>/dev/null; then
            echo "  _private (cloned)"
        else
            echo "  _private (skipped - no access?)"
        fi
    fi
    echo "Cloning tooling repositories..."
    for entry in $TOOLING_REPOS; do
        url="${entry%%,*}"
        dir="${entry##*,}"
        if [[ -d "$dir" ]]; then
            echo "  $dir (exists)"
        else
            if git clone "$url" "$dir" 2>/dev/null; then
                echo "  $dir (cloned)"
            else
                echo "  ERROR: $dir clone failed" >&2
                FAILED=1
            fi
        fi
    done
    exit "$FAILED"

# Install markdown-plan CLI tool
[private]
[script]
install-mdplan:
    set -e
    if command -v mdplan &>/dev/null; then
        echo "  mdplan (already installed)"
    else
        echo "  Installing mdplan..."
        if command -v pipx &>/dev/null; then
            pipx install ./utils/markdown-plan/python
        elif command -v uv &>/dev/null; then
            uv tool install ./utils/markdown-plan/python
        elif command -v pip3 &>/dev/null; then
            pip3 install --user ./utils/markdown-plan/python
        elif command -v pip &>/dev/null; then
            pip install --user ./utils/markdown-plan/python
        else
            echo "Error: pipx/uv/pip3/pip not found. Install with: brew install pipx" >&2
            exit 1
        fi
    fi

# Clean all build artifacts
[group('setup')]
[confirm('This will remove all build artifacts, node_modules, and caches. Continue?')]
[script]
clean:
    echo "Cleaning build artifacts..."

    # Rust targets (repos + nested wasm workspace)
    source scripts/scripts/resolve-repo.sh
    for dir in $(repos_by_toolchain rust) web-demo/wasm; do
        if [[ -d "$dir/target" ]]; then
            echo "  Cleaning $dir/target"
            rm -rf "$dir/target"
        fi
    done

    # Node modules and build outputs
    for dir in website web-demo; do
        if [[ -d "$dir/node_modules" ]]; then
            echo "  Cleaning $dir/node_modules"
            rm -rf "$dir/node_modules"
        fi
        if [[ -d "$dir/dist" ]]; then
            echo "  Cleaning $dir/dist"
            rm -rf "$dir/dist"
        fi
    done

    # Android build
    if [[ -d "android-app/app/build" ]]; then
        echo "  Cleaning android-app/app/build"
        rm -rf android-app/app/build
    fi

    # iOS build
    if [[ -d "ios/build" ]]; then
        echo "  Cleaning ios/build"
        rm -rf ios/build
    fi

    # Tmp and cache
    rm -rf tmp/* cache/*

    echo "Done!"

# Clean only Rust targets (faster)
[group('setup')]
[confirm('This will remove all Rust target directories. Continue?')]
[script]
clean-rust:
    source scripts/scripts/resolve-repo.sh
    echo "Cleaning Rust targets..."
    for dir in $(repos_by_toolchain rust) web-demo/wasm; do
        if [[ -d "$dir/target" ]]; then
            echo "  $dir/target"
            rm -rf "$dir/target"
        fi
    done
    echo "Done!"

# Compact git repos — aggressive gc on repos with large binary history.
# Binding repos (kotlin, ios, swift) accumulate native binaries (.so, .a)
# across releases. git gc reduces pack size ~30%.
[group('setup')]
[script]
git-compact:
    set -euo pipefail
    echo "── Compacting git repos ──"
    source scripts/scripts/for-each-repo.sh
    # Only gc repos >50MB — small repos don't benefit
    _compact_repo() {
        local label="$1" dir="$2"
        local size_kb size_mb new_kb new_mb freed
        size_kb=$(du -sk "${dir}/.git" 2>/dev/null | cut -f1)
        size_mb=$((size_kb / 1024))
        if [[ $size_mb -gt 50 ]]; then
            echo -n "  $label (${size_mb} MB) → "
            git -C "$dir" gc --aggressive --prune=now 2>/dev/null
            new_kb=$(du -sk "${dir}/.git" 2>/dev/null | cut -f1)
            new_mb=$((new_kb / 1024))
            freed=$((size_mb - new_mb))
            echo "${new_mb} MB (freed ${freed} MB)"
        fi
    }
    for_each_repo --no-root _compact_repo
    echo "Done!"

# Lint shell scripts for portability (shellcheck + GNU/BSD pattern checker)
[group('setup')]
[script]
shell-lint *files:
    set -euo pipefail
    ROOT="{{justfile_directory()}}"

    if [[ -z "{{ files }}" ]]; then
        echo "Scanning all .sh and .just files..."
        mapfile -t targets < <(find "$ROOT" -name '*.sh' -not -path '*/.git/*' -not -path '*/target/*' -not -path '*/node_modules/*' | sort)
        mapfile -t just_targets < <(find "$ROOT/just" -name '*.just' -not -path '*/.git/*' | sort)
        targets+=("${just_targets[@]}")
    else
        IFS=' ' read -ra targets <<< "{{ files }}"
    fi

    ERRORS=0

    # shellcheck (language-level portability)
    if command -v shellcheck &>/dev/null; then
        echo "── shellcheck ──"
        for f in "${targets[@]}"; do
            [[ "$f" == *.sh || "$f" == *.bash ]] || continue
            [[ -f "$f" ]] || continue
            if ! shellcheck -S warning "$f" 2>&1; then
                ERRORS=$((ERRORS + 1))
            fi
        done
        echo "  shellcheck done"
    else
        echo "  (shellcheck not installed — brew install shellcheck)"
    fi

    # Custom GNU/BSD portability checks
    echo "── portable-shell ──"
    if ! "$ROOT/scripts/hooks/check-portable-shell.sh" "${targets[@]}"; then
        ERRORS=$((ERRORS + 1))
    fi

    if [[ "$ERRORS" -gt 0 ]]; then
        echo ""
        echo "Shell lint found issues. See .claude/rules/portable-shell.md"
        exit 1
    fi
    echo ""
    echo "All shell scripts portable ✓"

# The four workflow-accuracy numbers session-end prints (ledger entries
# per 100 commits, stale active share, fix/feat ratio, already-fixed
# closures). Evidence base: problems/2026-07-21-process-meta-churn-ratio.
#   just workflow-metrics            # last 30 days
#   just workflow-metrics --days 90
[group('setup')]
workflow-metrics *args:
    scripts/scripts/workflow-accuracy-metrics.sh {{ args }}

# When each skill and just recipe was last used in this workspace, from the
# hook event log; never-used names first (vauchi/private#1198).
#   just last-used
#   just last-used --log ../vauchi-1/.claude/.session-errors   # another slot too
[group('setup')]
[positional-arguments]
last-used *args:
    @python3 scripts/scripts/last-used.py "$@"
