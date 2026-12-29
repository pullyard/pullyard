#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo "Usage: scripts/promote_release.sh <version> [--check] [--assets-file <tsv>]" >&2
    echo "  --check        only report whether the release is complete, change nothing" >&2
    echo "  --assets-file  with --check: read name, state, size and update time from a file instead of GitHub" >&2
    exit 2
}

VERSION=""
CHECK=0
ASSETS_FILE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1 ;;
        --assets-file) [ $# -ge 2 ] || usage; ASSETS_FILE="$2"; shift ;;
        -*) usage ;;
        *) [ -z "$VERSION" ] || usage; VERSION="${1#v}" ;;
    esac
    shift
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
[ -z "$ASSETS_FILE" ] || [ "$CHECK" = 1 ] || usage
TAG="v$VERSION"

EXPECTED=(
    "PullYard-$VERSION.dmg"
    "PullYard.dmg"
    "PullYard.dmg.sig"
    "Shipyard.dmg"
    "PullYard-windows-x64-setup.exe"
    "PullYard-windows-x64-setup.exe.sig"
    "PullYard-windows-x64-portable.zip"
    "PullYard-windows-arm64-setup.exe"
    "PullYard-windows-arm64-setup.exe.sig"
    "PullYard-windows-arm64-portable.zip"
    "PullYard-linux-x86_64.tar.gz"
    "PullYard-linux-x86_64.tar.gz.sig"
    "PullYard-linux-aarch64.tar.gz"
    "PullYard-linux-aarch64.tar.gz.sig"
    "PullYard-linux-x86_64.flatpak"
    "pullyard_${VERSION}_amd64.deb"
    "pullyard_${VERSION}_arm64.deb"
)

if [ -n "$ASSETS_FILE" ]; then
    ASSETS=$(cat "$ASSETS_FILE")
else
    if [ "$(gh release view "$TAG" --json isDraft --jq .isDraft)" = true ]; then
        echo "$TAG is a draft. Drafts have no tag, so the Windows and Linux workflows never ran for it." >&2
        exit 1
    fi
    ASSETS=$(gh release view "$TAG" --json assets --jq '.assets[] | [.name, .state, .size, .updatedAt] | @tsv')
fi

field() {
    printf '%s\n' "$ASSETS" | awk -F'\t' -v name="$1" -v column="$2" '$1 == name { print $column; exit }'
}

PROBLEMS=()
for name in "${EXPECTED[@]}"; do
    state=$(field "$name" 2)
    if [ -z "$state" ]; then
        PROBLEMS+=("missing: $name")
    elif [ "$state" != uploaded ] || [ "$(field "$name" 3)" = 0 ]; then
        PROBLEMS+=("upload not finished: $name")
    fi
done

# A re-run workflow replaces its files after signing, which leaves signatures that no longer match.
for name in "${EXPECTED[@]}"; do
    case "$name" in
        *-setup.exe | *.tar.gz)
            built=$(field "$name" 4)
            signed=$(field "$name.sig" 4)
            if [ -n "$built" ] && [ -n "$signed" ] && [[ "$signed" < "$built" ]]; then
                PROBLEMS+=("signature older than the file: $name.sig")
            fi
            ;;
    esac
done

if [ ${#PROBLEMS[@]} -gt 0 ]; then
    echo "$TAG is not complete:" >&2
    printf '  %s\n' "${PROBLEMS[@]}" >&2
    echo "Re-run the failed workflow jobs for missing files and scripts/sign_release.sh $VERSION for signatures, then try again." >&2
    exit 1
fi
echo "$TAG is complete: all ${#EXPECTED[@]} files are attached."
[ -z "$ASSETS_FILE" ] || exit 0

LATEST=$(gh api 'repos/{owner}/{repo}/releases/latest' --jq .tag_name)
PREVIOUS="$LATEST"
if [ "$LATEST" = "$TAG" ]; then
    PREVIOUS=$({ gh release list --exclude-drafts --exclude-pre-releases --limit 100 --json tagName --jq '.[].tagName'; echo "$TAG"; } \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -Vu | grep -xB1 -F "$TAG" | head -1)
fi
print_rollback() {
    echo "Rollback (stops offering $TAG; copies that already updated stay on it):"
    echo "  gh release edit $PREVIOUS --latest && gh release edit $TAG --prerelease"
}

if [ "$LATEST" = "$TAG" ]; then
    echo "$TAG is already the latest release."
    print_rollback
    exit 0
fi
if [ "$(printf '%s\n' "$LATEST" "$TAG" | sort -V | tail -1)" != "$TAG" ]; then
    echo "$TAG is older than the latest release $LATEST, so it cannot be promoted." >&2
    exit 1
fi
if [ "$CHECK" = 1 ]; then
    echo "Check only, nothing changed. The latest release is still $LATEST."
    print_rollback
    exit 0
fi

print_rollback
gh release edit "$TAG" --prerelease=false --latest
LATEST=$(gh api 'repos/{owner}/{repo}/releases/latest' --jq .tag_name)
if [ "$LATEST" != "$TAG" ]; then
    echo "GitHub still reports $LATEST as the latest release. Check $TAG on GitHub." >&2
    exit 1
fi
echo "$TAG is now the latest release."
