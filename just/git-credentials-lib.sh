#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

# Sourced by the `just git` recipes that reach a remote, after
# for-each-repo.sh. Public repositories fetch anonymously, so a credential
# helper that cannot start goes unnoticed until the first private
# repository, where git asks for a username in the middle of the run and
# the helper's own message is lost (private#1547).

_GIT_CREDENTIAL_AUTHORITIES_PROBED=" "
_GIT_CREDENTIAL_HELPER_FAILED=0

_git_askpass_can_answer() {
    [[ -n "${GIT_ASKPASS:-}" || -n "${SSH_ASKPASS:-}" ]] && return 0
    [[ -n "$(git -C "$1" config --get core.askPass 2>/dev/null)" ]]
}

_git_probe_credential_helper() {
    local dir="$2" url authority host helper_said
    url=$(git -C "$dir" remote get-url origin 2>/dev/null) || return 0
    [[ "$url" == https://* ]] || return 0
    authority=${url#https://}
    authority=${authority%%/*}
    case "$_GIT_CREDENTIAL_AUTHORITIES_PROBED" in *" $authority "*) return 0 ;; esac
    _GIT_CREDENTIAL_AUTHORITIES_PROBED="$_GIT_CREDENTIAL_AUTHORITIES_PROBED$authority "

    # The authority may hold a token (https://user:token@host): it reaches
    # git on stdin only, and messages name the bare host.
    host=${authority##*@}
    # Without a helper git has nothing to ask, and an anonymous fetch of
    # public repositories is a supported setup.
    [[ -n "$(git -C "$dir" config --get-urlmatch credential.helper "https://$host" 2>/dev/null)" ]] || return 0

    # An empty GIT_ASKPASS keeps git from opening an askpass dialog, and
    # GCM_INTERACTIVE keeps Git Credential Manager from opening a browser:
    # the probe must ask the helper only.
    if helper_said=$(printf 'url=https://%s\n\n' "$authority" \
            | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' GCM_INTERACTIVE=never \
                git -C "$dir" credential fill 2>&1 >/dev/null); then
        return 0
    fi
    helper_said=$(printf '%s\n' "$helper_said" | grep -v '^fatal: could not read ' || true)
    [[ -n "$helper_said" ]] || helper_said="(the helper printed no error)"

    if _git_askpass_can_answer "$dir"; then
        printf '! git credentials: the credential helper for https://%s returned no credential;\n' "$host" >&2
        printf '  git will ask through the askpass program instead.\n' >&2
        printf '%s\n' "$helper_said" | sed 's/^/    /' >&2
        return 0
    fi
    printf '✗ git credentials: the credential helper for https://%s returned no credential.\n' "$host" >&2
    printf '%s\n' "$helper_said" | sed 's/^/    /' >&2
    printf '  Git would ask for a username at the first private repository.\n' >&2
    printf '  Fix the helper (for glab: glab auth status), then run this again.\n' >&2
    _GIT_CREDENTIAL_HELPER_FAILED=1
}

require_git_credentials() {
    for_each_repo _git_probe_credential_helper
    return "$_GIT_CREDENTIAL_HELPER_FAILED"
}
