#!/bin/bash
set -euo pipefail

usage() {
    echo "Usage: scripts/check_tour.sh shots <tour source file> <screenshot folder> [extra names...]" >&2
    echo "       scripts/check_tour.sh github <minimum API calls left> <owner/repo#number>..." >&2
    exit 2
}

check_shots() {
    [ $# -ge 2 ] || usage
    local source="$1" dir="$2" names missing=() file name
    shift 2
    names=$(grep -oE '(\.shot|[[:space:]]Shot)\("[^"]+"\)' "$source" | sed -E 's/^[^"]*"([^"]+)".*$/\1/' || true)
    if [ "$(printf '%s\n' "$names" | grep -c .)" -lt 20 ]; then
        echo "Could not read the screenshot names from $source" >&2
        return 1
    fi
    names=$(printf '%s\n' "$names" "$@" | grep . | sort -u)
    for name in $names; do
        [ -s "$dir/$name.png" ] || missing+=("$name")
    done
    for file in "$dir"/*.png; do
        [ -e "$file" ] || continue
        name=$(basename "$file" .png)
        printf '%s\n' "$names" | grep -qxF -- "$name" || echo "Extra screenshot in $dir: $name"
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo "$dir: ${#missing[@]} of $(printf '%s\n' "$names" | wc -l | tr -d ' ') screenshots missing: ${missing[*]}" >&2
        return 1
    fi
    echo "$dir: all $(printf '%s\n' "$names" | wc -l | tr -d ' ') screenshots present"
}

check_github() {
    [ $# -ge 2 ] || usage
    local minimum="$1" attempt pr left reachable
    shift
    for attempt in 1 2 3 4 5; do
        reachable=1
        for pr in "$@"; do
            gh api "repos/${pr%#*}/pulls/${pr#*#}" --silent || reachable=0
        done
        left=$(gh api rate_limit --jq '[.resources.core.remaining, .resources.graphql.remaining] | min') || reachable=0
        [ "$reachable" = 0 ] || break
        [ "$attempt" = 5 ] || sleep "${CHECK_TOUR_DELAY:-20}"
    done
    if [ "$reachable" = 0 ]; then
        echo "::error title=GitHub API unavailable::The UI tour needs live GitHub data and the API did not answer. Re-run the job later."
        return 1
    fi
    echo "GitHub API calls left: $left"
    if [ "$left" -lt "$minimum" ]; then
        echo "::error title=GitHub API rate limit::The UI tour needs live GitHub data and only $left API calls are left. Re-run the job after the hourly limit resets."
        return 1
    fi
}

command="${1:-}"
[ $# -gt 0 ] && shift
case "$command" in
    shots) check_shots "$@" ;;
    github) check_github "$@" ;;
    *) usage ;;
esac
