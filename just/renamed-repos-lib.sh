#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Sourced by session-init and clone-repos. A repository renamed in GitLab
# keeps its old directory in every slot cloned before the rename, and the
# registry (repos.toml) names the new one. Cloning the new name beside the
# old checkout would leave two copies, the old one holding the branches
# and local work.

# old:new, one pair per renamed repository (ADR-078, private#1029, private#1233, private#1234).
RENAMED_REPO_DIRS=(
    "linux-gtk:gtk-display"
    "linux-qt:qt-display"
    "windows:windows-app"
    "android:android-app"
    "cli:cli-display"
    "tui:tui-display"
)

_renamed_repo_url() {
    local old="$1" new="$2" url="$3" base suffix authority
    case "$url" in
        */"$old.git") base=${url%/"$old.git"}; suffix=.git ;;
        */"$old") base=${url%/"$old"}; suffix="" ;;
        *) printf '%s\n' "$url"; return 0 ;;
    esac
    case "$base" in
        git@gitlab.com:vauchi|git@github.com:vauchi|\
        https://gitlab.com/vauchi|https://github.com/vauchi|\
        http://gitlab.com/vauchi|http://github.com/vauchi|\
        ssh://git@gitlab.com/vauchi|ssh://git@github.com/vauchi)
            printf '%s/%s%s\n' "$base" "$new" "$suffix" ;;
        https://*@gitlab.com/vauchi|https://*@github.com/vauchi)
            authority=${base#https://}
            authority=${authority%/vauchi}
            if [[ "$authority" != */* ]]; then
                printf '%s/%s%s\n' "$base" "$new" "$suffix"
            else
                printf '%s\n' "$url"
            fi
            ;;
        *) printf '%s\n' "$url" ;;
    esac
}

_repair_renamed_repo_remotes() {
    local directory="$1" old="$2" new="$3" mode="$4"
    local remotes remote kind values local_values value replacement key read_result label
    if git -C "$directory" config --fixed-value --get remote.__rename_probe__.url __none__ >/dev/null 2>&1; then
        :
    else
        read_result=$?
        if [[ "$read_result" != 1 ]]; then
            echo "  ERROR: Git configuration preflight failed in $directory; Git 2.30+ with --fixed-value is required; work is preserved" >&2
            return 1
        fi
    fi
    if ! remotes=$(git -C "$directory" remote); then
        echo "  ERROR: could not read remotes in $directory; repair Git configuration before retrying" >&2
        return 1
    fi
    while IFS= read -r remote; do
        [[ -n "$remote" ]] || continue
        for kind in url pushurl; do
            key="remote.$remote.$kind"
            if values=$(git -C "$directory" config --get-all "$key"); then
                :
            else
                read_result=$?
                [[ "$read_result" == 1 ]] && continue
                echo "  ERROR: could not read $remote URLs in $directory; work is preserved" >&2
                return 1
            fi
            if local_values=$(git -C "$directory" config --local --get-all "$key"); then
                :
            else
                read_result=$?
                if [[ "$read_result" != 1 ]]; then
                    echo "  ERROR: could not read local $remote URLs in $directory; work is preserved" >&2
                    return 1
                fi
                local_values=""
            fi
            while IFS= read -r value; do
                replacement=$(_renamed_repo_url "$old" "$new" "$value")
                [[ "$replacement" != "$value" ]] || continue
                if [[ "$local_values" != "$values" ]]; then
                    echo "  ERROR: inherited $remote URL in $directory requires an owner configuration update before migration; work is preserved" >&2
                    return 1
                fi
                [[ "$mode" == apply ]] || continue
                label=""
                [[ "$kind" != pushurl ]] || label=" push"
                if ! git -C "$directory" config --fixed-value --replace-all "$key" "$replacement" "$value"; then
                    echo "  ERROR: could not update $remote$label URL in $new; work is preserved there; retry after repairing Git configuration" >&2
                    return 1
                fi
                echo "  $new: updated $remote$label URL"
            done <<< "$values"
        done
    done <<< "$remotes"
}

# Read configuration before moving work. A failed write after the move is
# recoverable on the next run, including a manually moved checkout (#1234).
migrate_renamed_repo_dirs() {
    local root="$1" pair old new directory moved refused=0
    for pair in "${RENAMED_REPO_DIRS[@]}"; do
        old="${pair%%:*}"
        new="${pair##*:}"
        directory="$root/$new"
        moved=0
        if [[ -e "$root/$old/.git" ]]; then
            if [[ -e "$root/$new" ]]; then
                echo "  ERROR: both $old and $new exist in $root; move the work you need into $new, then remove $old" >&2
                refused=1
                continue
            fi
            directory="$root/$old"
            moved=1
        fi
        [[ -e "$directory/.git" ]] || continue
        if ! _repair_renamed_repo_remotes "$directory" "$old" "$new" check; then
            refused=1
            continue
        fi
        if [[ "$moved" == 1 ]]; then
            if ! mv "$root/$old" "$root/$new"; then
                echo "  ERROR: could not move $old to $new in $root; close what holds $old open, then run session-init again" >&2
                refused=1
                continue
            fi
        fi
        if ! _repair_renamed_repo_remotes "$root/$new" "$old" "$new" apply; then
            refused=1
            continue
        fi
        if [[ "$moved" == 1 ]]; then
            echo "  $old -> $new (renamed repository; build directories with absolute paths need a reconfigure)"
        fi
    done
    return "$refused"
}
