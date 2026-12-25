#!/usr/bin/env bash
#
# Downstream-only Patch Archiver
#
# Standalone: can be invoked from any directory. No local source or archive
# repository clone is required.
#
# Usage:
#   bash /path/to/archive-downstream.sh OWNER/REPO
#   SOURCE_REPO=OWNER/REPO bash /path/to/archive-downstream.sh
#
# All repositories, generated patches and verification worktrees are stored
# in a system temporary directory, which is removed on exit.
#
# Branch mapping:
#   Each fork branch is compared ONLY with the upstream branch of the same
#   name. Missing upstream branches and unrelated histories are skipped.
#   No fallback to the upstream default branch is performed.
#
# Patch layout:
#   upstream-owner|upstream-repo/main.diff
#   upstream-owner|upstream-repo/dev.diff
#   upstream-owner|upstream-repo/feature/example.diff
#
# Each patch is a consolidated net diff from that branch pair's merge-base
# to the fork branch tip. It does not preserve commit history.
#
# Limitations:
#   - Git LFS objects are not embedded; only pointer files are included.
#   - Submodule/gitlink changes are rejected.
#
# Safety:
#   - Every non-empty patch is independently applied and tree-verified.
#   - All patches must pass before the archive repository is modified.
#   - Empty patches are skipped; existing patches are not overwritten by them.
#   - Stale patches are retained; no automatic deletion.
#   - Only generated patch paths are staged.
#   - No force-push.
#

set -Eeuo pipefail
IFS=$'\n\t'

# ============================================================================
# Configuration
# ============================================================================

SOURCE_REPO="${SOURCE_REPO:-}"
SOURCE_URL="${SOURCE_URL:-}"
UPSTREAM_URL="${UPSTREAM_URL:-}"

TARGET_REPO="${TARGET_REPO:-takomitkm/downstream-only-patches}"
TARGET_BRANCH="${TARGET_BRANCH:-main}"
TARGET_URL="${TARGET_URL:-}"

GITHUB_BACKEND="${GITHUB_BACKEND:-gh}"  # gh | api
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"

GH_BIN="${GH_BIN:-gh}"
GIT_BIN="${GIT_BIN:-git}"
CURL_BIN="${CURL_BIN:-curl}"
JQ_BIN="${JQ_BIN:-jq}"

API_TOKEN="${API_TOKEN:-${GH_TOKEN:-${GITHUB_TOKEN:-}}}"

COMMIT_NAME="${COMMIT_NAME:-}"
COMMIT_EMAIL="${COMMIT_EMAIL:-}"

# First positional argument takes precedence over environment configuration.
SOURCE_REPO="${1:-${SOURCE_REPO:-${GITHUB_REPOSITORY:-}}}"

# ============================================================================
# Helpers
# ============================================================================

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

WORK_DIR=""

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

on_error() {
    local rc=$?
    printf 'ERROR: unexpected failure at line %s (exit code %s).\n' \
        "${BASH_LINENO[0]:-unknown}" "$rc" >&2
    exit "$rc"
}

valid_repo() {
    [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]
}

repo_from_url() {
    local url="$1"

    url="${url%.git}"
    url="${url%%\?*}"
    url="${url%%#*}"

    if [[ "$url" =~ ^https?://[^/]+/([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^ssh://git@[^/]+/([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^git@[^:]+:([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        die "Cannot extract owner/repo from Git URL: $url"
    fi
}

api_get() {
    local endpoint="${1#/}"

    case "$GITHUB_BACKEND" in
        gh)
            "$GH_BIN" api "$endpoint"
            ;;
        api)
            local -a headers
            headers=(-H "Accept: application/vnd.github+json")

            if [[ -n "$API_TOKEN" ]]; then
                headers+=(-H "Authorization: Bearer $API_TOKEN")
            fi

            "$CURL_BIN" --fail --silent --show-error \
                "${headers[@]}" \
                "${GITHUB_API_URL%/}/$endpoint"
            ;;
        *)
            die "GITHUB_BACKEND must be 'gh' or 'api'."
            ;;
    esac
}

list_ref_branches() {
    "$GIT_BIN" --git-dir="$1" for-each-ref \
        --format='%(refname:strip=2)' "$2" |
        LC_ALL=C sort
}

# ============================================================================
# Preflight
# ============================================================================

trap cleanup EXIT
trap on_error ERR

require_command "$GIT_BIN"
require_command "$JQ_BIN"

case "$GITHUB_BACKEND" in
    gh)
        require_command "$GH_BIN"
        ;;
    api)
        require_command "$CURL_BIN"
        ;;
    *)
        die "GITHUB_BACKEND must be 'gh' or 'api'."
        ;;
esac

[[ -n "$SOURCE_REPO" ]] ||
    die "Usage: $0 OWNER/REPO (or set SOURCE_REPO)."

valid_repo "$SOURCE_REPO" ||
    die "SOURCE_REPO must be in owner/repo format."

valid_repo "$TARGET_REPO" ||
    die "TARGET_REPO must be in owner/repo format."

[[ -n "$TARGET_BRANCH" ]] ||
    die "TARGET_BRANCH cannot be empty."

if [[ -z "$SOURCE_URL" ]]; then
    SOURCE_URL="https://github.com/$SOURCE_REPO.git"
fi

info "Source fork: $SOURCE_REPO"

# ============================================================================
# Resolve upstream
# ============================================================================

SOURCE_JSON="$(api_get "repos/$SOURCE_REPO")" ||
    die "Cannot read source repository metadata. Check API access and authentication."

if [[ -z "$UPSTREAM_URL" ]]; then
    UPSTREAM_URL="$(
        "$JQ_BIN" -er '.parent.clone_url // empty' <<<"$SOURCE_JSON"
    )" || die "No direct fork parent found. Set UPSTREAM_URL explicitly."
fi

UPSTREAM_REPO="$(repo_from_url "$UPSTREAM_URL")"

valid_repo "$UPSTREAM_REPO" ||
    die "Cannot determine upstream owner/repo."

if [[ -n "$TARGET_URL" ]]; then
    ARCHIVE_URL="$TARGET_URL"
else
    ARCHIVE_URL="https://github.com/$TARGET_REPO.git"
fi

info "Upstream: $UPSTREAM_REPO"
info "Archive:  $TARGET_REPO ($TARGET_BRANCH)"

# ============================================================================
# Temporary workspace
# ============================================================================

WORK_DIR="$(
    mktemp -d "${TMPDIR:-/tmp}/downstream-archive.XXXXXXXX"
)" || die "Cannot create system temporary directory."

SOURCE_GIT="$WORK_DIR/source.git"
PATCH_ROOT="$WORK_DIR/patches"
VERIFY_ROOT="$WORK_DIR/verify"

mkdir -p "$PATCH_ROOT" "$VERIFY_ROOT"

"$GIT_BIN" init --bare "$SOURCE_GIT" >/dev/null

info "Fetching all source and upstream branches..."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags "$SOURCE_URL" \
    '+refs/heads/*:refs/source/*' ||
    die "Failed to fetch source fork branches."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags "$UPSTREAM_URL" \
    '+refs/heads/*:refs/upstream/*' ||
    die "Failed to fetch upstream branches."

SOURCE_BRANCHES=()

while IFS= read -r branch; do
    [[ -n "$branch" ]] && SOURCE_BRANCHES+=("$branch")
done < <(list_ref_branches "$SOURCE_GIT" refs/source)

(("${#SOURCE_BRANCHES[@]}" > 0)) ||
    die "Source fork has no fetched branches."

info "Found ${#SOURCE_BRANCHES[@]} source branches."

# ============================================================================
# Process every source branch independently
# ============================================================================

# Archive by upstream repository, not by fork repository.
# Example: upstream-owner/upstream-repo -> upstream-owner|upstream-repo
ARCHIVE_DIR="${UPSTREAM_REPO/\//|}"

GENERATED_PATHS=()
GENERATED_BRANCHES=()

SKIPPED=0
EMPTY=0

for branch in "${SOURCE_BRANCHES[@]}"; do
    source_ref="refs/source/$branch"
    upstream_ref="refs/upstream/$branch"

    # Strict same-name matching. Never fall back to upstream default branch.
    if ! "$GIT_BIN" --git-dir="$SOURCE_GIT" \
        show-ref --verify --quiet "$upstream_ref"; then
        warn "SKIP $branch: no same-named upstream branch."
        ((SKIPPED += 1))
        continue
    fi

    source_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse "$source_ref"
    )"

    upstream_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse "$upstream_ref"
    )"

    # Each branch pair gets its own merge-base.
    if ! base_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            merge-base "$upstream_ref" "$source_ref"
    )"; then
        warn "SKIP $branch: no common ancestor with upstream."
        ((SKIPPED += 1))
        continue
    fi

    patch_file="$PATCH_ROOT/$branch.diff"
    mkdir -p "$(dirname "$patch_file")"

    # Reject changed gitlinks. A patch cannot embed the referenced
    # submodule repository contents.
    raw_diff="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            diff --raw --no-abbrev "$base_sha" "$source_sha"
    )"

    if grep -Eq \
        '^:[0-7]{6} 160000 |^:160000 [0-7]{6} ' \
        <<<"$raw_diff"; then
        die "Branch '$branch' changes a submodule (gitlink mode 160000). Refusing the archive update."
    fi

    info "Generating patch: $branch"

    "$GIT_BIN" --git-dir="$SOURCE_GIT" diff \
        --binary \
        --full-index \
        --no-ext-diff \
        "$base_sha" "$source_sha" -- >"$patch_file"

    # A branch can contain commits but still have an empty net diff.
    if [[ ! -s "$patch_file" ]]; then
        warn "SKIP $branch: net diff is empty."
        rm -f -- "$patch_file"
        ((EMPTY += 1))
        continue
    fi

    # ------------------------------------------------------------------------
    # Independent patch verification
    # ------------------------------------------------------------------------

    verify_dir="$VERIFY_ROOT/$branch"
    mkdir -p "$(dirname "$verify_dir")"

    "$GIT_BIN" init -q "$verify_dir"

    "$GIT_BIN" -C "$verify_dir" fetch -q --no-tags \
        "$SOURCE_GIT" "$source_ref"

    "$GIT_BIN" -C "$verify_dir" checkout -q --detach "$base_sha"

    "$GIT_BIN" -C "$verify_dir" apply --check "$patch_file" ||
        die "Patch for '$branch' cannot be applied to its merge-base."

    "$GIT_BIN" -C "$verify_dir" apply --index "$patch_file" ||
        die "Patch application failed for '$branch'."

    actual_tree="$(
        "$GIT_BIN" -C "$verify_dir" write-tree
    )"

    expected_tree="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            rev-parse "$source_sha^{tree}"
    )"

    if [[ "$actual_tree" != "$expected_tree" ]]; then
        printf '    Expected tree: %s\n' "$expected_tree" >&2
        printf '    Actual tree:   %s\n' "$actual_tree" >&2
        die "Patch verification failed for '$branch'."
    fi

    # Preserve branch hierarchy in the archive repository.
    relative_path="$ARCHIVE_DIR/$branch.diff"

    GENERATED_PATHS+=("$relative_path")
    GENERATED_BRANCHES+=("$branch")

    changed_files="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            diff --name-only "$base_sha" "$source_sha" |
            wc -l | tr -d '[:space:]'
    )"

    patch_bytes="$(
        wc -c <"$patch_file" | tr -d '[:space:]'
    )"

    info "VERIFIED $branch"
    printf '    Base:          %s\n' "$base_sha"
    printf '    Source:        %s\n' "$source_sha"
    printf '    Changed paths: %s\n' "$changed_files"
    printf '    Patch size:    %s bytes\n' "$patch_bytes"
    printf '    Archive path:  %s\n' "$relative_path"
done

info "Branch scan complete."
printf '    Generated: %s\n' "${#GENERATED_PATHS[@]}"
printf '    Skipped:   %s\n' "$SKIPPED"
printf '    Empty:     %s\n' "$EMPTY"

(("${#GENERATED_PATHS[@]}" > 0)) ||
    die "No non-empty verified patches were generated. Archive repository was not changed."

# ============================================================================
# Update archive repository
# ============================================================================

TARGET_DIR="$WORK_DIR/archive"

info "Cloning archive repository..."

"$GIT_BIN" clone \
    --branch "$TARGET_BRANCH" \
    --single-branch \
    "$ARCHIVE_URL" \
    "$TARGET_DIR" ||
    die "Cannot clone archive repository/branch. Check URL, branch and Git credentials."

# All branch patches have already passed verification.
# Copy and stage only the generated patch paths.
for i in "${!GENERATED_PATHS[@]}"; do
    relative_path="${GENERATED_PATHS[$i]}"
    branch="${GENERATED_BRANCHES[$i]}"

    mkdir -p "$TARGET_DIR/$(dirname "$relative_path")"

    cp -- \
        "$PATCH_ROOT/$branch.diff" \
        "$TARGET_DIR/$relative_path"

    "$GIT_BIN" -C "$TARGET_DIR" add -- "$relative_path"
done

# ============================================================================
# Commit and push
# ============================================================================

if [[ -n "$COMMIT_NAME" ]]; then
    "$GIT_BIN" -C "$TARGET_DIR" config user.name "$COMMIT_NAME"
fi

if [[ -n "$COMMIT_EMAIL" ]]; then
    "$GIT_BIN" -C "$TARGET_DIR" config user.email "$COMMIT_EMAIL"
fi

[[ -n "$("$GIT_BIN" -C "$TARGET_DIR" config user.name || true)" ]] ||
    die "Git user.name is not configured. Set COMMIT_NAME or configure Git."

[[ -n "$("$GIT_BIN" -C "$TARGET_DIR" config user.email || true)" ]] ||
    die "Git user.email is not configured. Set COMMIT_EMAIL or configure Git."

if "$GIT_BIN" -C "$TARGET_DIR" diff --cached --quiet; then
    info "All generated patches are already up to date. No commit or push needed."
    exit 0
fi

"$GIT_BIN" -C "$TARGET_DIR" commit \
    -m "Archive downstream patches for $UPSTREAM_REPO"

info "Pushing archive updates..."

"$GIT_BIN" -C "$TARGET_DIR" push \
    origin "HEAD:refs/heads/$TARGET_BRANCH"

printf '\n'
info "Archive completed successfully."
printf '    Source:   %s\n' "$SOURCE_REPO"
printf '    Upstream: %s\n' "$UPSTREAM_REPO"
printf '    Branches: %s\n' "${#GENERATED_BRANCHES[@]}"
printf '    Target:   %s/%s\n' "$TARGET_REPO" "$ARCHIVE_DIR"
printf '    Browse:   https://github.com/%s/tree/%s/%s\n' \
    "$TARGET_REPO" "$TARGET_BRANCH" "$ARCHIVE_DIR"#!/usr/bin/env bash
#
# Downstream-only Patch Archiver
#
# Standalone: can be invoked from any directory. No local source or archive
# repository clone is required.
#
# Usage:
#   bash /path/to/archive-downstream.sh OWNER/REPO
#   SOURCE_REPO=OWNER/REPO bash /path/to/archive-downstream.sh
#
# All repositories, generated patches and verification worktrees are stored
# in a system temporary directory, which is removed on exit.
#
# Branch mapping:
#   Each fork branch is compared ONLY with the upstream branch of the same
#   name. Missing upstream branches and unrelated histories are skipped.
#   No fallback to the upstream default branch is performed.
#
# Patch layout:
#   owner|repo/main.diff
#   owner|repo/dev.diff
#   owner|repo/feature/example.diff
#
# Each patch is a consolidated net diff from that branch pair's merge-base
# to the fork branch tip. It does not preserve commit history.
#
# Limitations:
#   - Git LFS objects are not embedded; only pointer files are included.
#   - Submodule/gitlink changes are rejected.
#
# Safety:
#   - Every non-empty patch is independently applied and tree-verified.
#   - All patches must pass before the archive repository is modified.
#   - Empty patches are skipped; existing patches are not overwritten by them.
#   - Stale patches are retained; no automatic deletion.
#   - Only generated patch paths are staged.
#   - No force-push.
#

set -Eeuo pipefail
IFS=$'\n\t'

# ============================================================================
# Configuration
# ============================================================================
# Values can be configured here or supplied as environment variables.

SOURCE_REPO="${SOURCE_REPO:-}"
SOURCE_URL="${SOURCE_URL:-}"
UPSTREAM_URL="${UPSTREAM_URL:-}"

TARGET_REPO="${TARGET_REPO:-takomitkm/downstream-only-patches}"
TARGET_BRANCH="${TARGET_BRANCH:-main}"
TARGET_URL="${TARGET_URL:-}"

GITHUB_BACKEND="${GITHUB_BACKEND:-gh}"  # gh | api
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"

GH_BIN="${GH_BIN:-gh}"
GIT_BIN="${GIT_BIN:-git}"
CURL_BIN="${CURL_BIN:-curl}"
JQ_BIN="${JQ_BIN:-jq}"

API_TOKEN="${API_TOKEN:-${GH_TOKEN:-${GITHUB_TOKEN:-}}}"

COMMIT_NAME="${COMMIT_NAME:-}"
COMMIT_EMAIL="${COMMIT_EMAIL:-}"

# First positional argument takes precedence over environment configuration.
SOURCE_REPO="${1:-${SOURCE_REPO:-${GITHUB_REPOSITORY:-}}}"

# ============================================================================
# Helpers
# ============================================================================

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

WORK_DIR=""

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

on_error() {
    local rc=$?
    printf 'ERROR: unexpected failure at line %s (exit code %s).\n' \
        "${BASH_LINENO[0]:-unknown}" "$rc" >&2
    exit "$rc"
}

valid_repo() {
    [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]
}

repo_from_url() {
    local url="$1"

    url="${url%.git}"
    url="${url%%\?*}"
    url="${url%%#*}"

    if [[ "$url" =~ ^https?://[^/]+/([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^ssh://git@[^/]+/([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^git@[^:]+:([^/]+/[^/]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        die "Cannot extract owner/repo from Git URL: $url"
    fi
}

api_get() {
    local endpoint="${1#/}"

    case "$GITHUB_BACKEND" in
        gh)
            "$GH_BIN" api "$endpoint"
            ;;
        api)
            local -a headers
            headers=(-H "Accept: application/vnd.github+json")

            if [[ -n "$API_TOKEN" ]]; then
                headers+=(-H "Authorization: Bearer $API_TOKEN")
            fi

            "$CURL_BIN" --fail --silent --show-error \
                "${headers[@]}" \
                "${GITHUB_API_URL%/}/$endpoint"
            ;;
        *)
            die "GITHUB_BACKEND must be 'gh' or 'api'."
            ;;
    esac
}

list_ref_branches() {
    "$GIT_BIN" --git-dir="$1" for-each-ref \
        --format='%(refname:strip=2)' "$2" |
        LC_ALL=C sort
}

# ============================================================================
# Preflight
# ============================================================================

trap cleanup EXIT
trap on_error ERR

require_command "$GIT_BIN"
require_command "$JQ_BIN"

case "$GITHUB_BACKEND" in
    gh)
        require_command "$GH_BIN"
        ;;
    api)
        require_command "$CURL_BIN"
        ;;
    *)
        die "GITHUB_BACKEND must be 'gh' or 'api'."
        ;;
esac

[[ -n "$SOURCE_REPO" ]] ||
    die "Usage: $0 OWNER/REPO (or set SOURCE_REPO)."

valid_repo "$SOURCE_REPO" ||
    die "SOURCE_REPO must be in owner/repo format."

valid_repo "$TARGET_REPO" ||
    die "TARGET_REPO must be in owner/repo format."

[[ -n "$TARGET_BRANCH" ]] ||
    die "TARGET_BRANCH cannot be empty."

if [[ -z "$SOURCE_URL" ]]; then
    SOURCE_URL="https://github.com/$SOURCE_REPO.git"
fi

info "Source fork: $SOURCE_REPO"

# ============================================================================
# Resolve upstream
# ============================================================================

SOURCE_JSON="$(api_get "repos/$SOURCE_REPO")" ||
    die "Cannot read source repository metadata. Check API access and authentication."

if [[ -z "$UPSTREAM_URL" ]]; then
    UPSTREAM_URL="$(
        "$JQ_BIN" -er '.parent.clone_url // empty' <<<"$SOURCE_JSON"
    )" || die "No direct fork parent found. Set UPSTREAM_URL explicitly."
fi

UPSTREAM_REPO="$(repo_from_url "$UPSTREAM_URL")"

valid_repo "$UPSTREAM_REPO" ||
    die "Cannot determine upstream owner/repo."

if [[ -n "$TARGET_URL" ]]; then
    ARCHIVE_URL="$TARGET_URL"
else
    ARCHIVE_URL="https://github.com/$TARGET_REPO.git"
fi

info "Upstream: $UPSTREAM_REPO"
info "Archive:  $TARGET_REPO ($TARGET_BRANCH)"

# ============================================================================
# Temporary workspace
# ============================================================================

WORK_DIR="$(
    mktemp -d "${TMPDIR:-/tmp}/downstream-archive.XXXXXXXX"
)" || die "Cannot create system temporary directory."

SOURCE_GIT="$WORK_DIR/source.git"
PATCH_ROOT="$WORK_DIR/patches"
VERIFY_ROOT="$WORK_DIR/verify"

mkdir -p "$PATCH_ROOT" "$VERIFY_ROOT"

"$GIT_BIN" init --bare "$SOURCE_GIT" >/dev/null

# Fetch all branches into isolated refs. This does not modify any local
# repository, because the script does not use the caller's working directory.
info "Fetching all source and upstream branches..."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags "$SOURCE_URL" \
    '+refs/heads/*:refs/source/*' ||
    die "Failed to fetch source fork branches."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags "$UPSTREAM_URL" \
    '+refs/heads/*:refs/upstream/*' ||
    die "Failed to fetch upstream branches."

SOURCE_BRANCHES=()

while IFS= read -r branch; do
    [[ -n "$branch" ]] && SOURCE_BRANCHES+=("$branch")
done < <(list_ref_branches "$SOURCE_GIT" refs/source)

(("${#SOURCE_BRANCHES[@]}" > 0)) ||
    die "Source fork has no fetched branches."

info "Found ${#SOURCE_BRANCHES[@]} source branches."

# ============================================================================
# Process every source branch independently
# ============================================================================

ARCHIVE_DIR="${UPSTREAM_REPO/\//|}"

GENERATED_PATHS=()
GENERATED_BRANCHES=()

SKIPPED=0
EMPTY=0

for branch in "${SOURCE_BRANCHES[@]}"; do
    source_ref="refs/source/$branch"
    upstream_ref="refs/upstream/$branch"

    # Strict same-name matching. Never fall back to upstream default branch.
    if ! "$GIT_BIN" --git-dir="$SOURCE_GIT" \
        show-ref --verify --quiet "$upstream_ref"; then
        warn "SKIP $branch: no same-named upstream branch."
        ((SKIPPED += 1))
        continue
    fi

    source_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse "$source_ref"
    )"

    upstream_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse "$upstream_ref"
    )"

    # Each branch pair gets its own merge-base.
    if ! base_sha="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            merge-base "$upstream_ref" "$source_ref"
    )"; then
        warn "SKIP $branch: no common ancestor with upstream."
        ((SKIPPED += 1))
        continue
    fi

    patch_file="$PATCH_ROOT/$branch.diff"
    mkdir -p "$(dirname "$patch_file")"

    # Reject changed gitlinks. A patch cannot embed the referenced
    # submodule repository contents.
    raw_diff="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            diff --raw --no-abbrev "$base_sha" "$source_sha"
    )"

    if grep -Eq \
        '^:[0-7]{6} 160000 |^:160000 [0-7]{6} ' \
        <<<"$raw_diff"; then
        die "Branch '$branch' changes a submodule (gitlink mode 160000). Refusing the archive update."
    fi

    info "Generating patch: $branch"

    "$GIT_BIN" --git-dir="$SOURCE_GIT" diff \
        --binary \
        --full-index \
        --no-ext-diff \
        "$base_sha" "$source_sha" -- >"$patch_file"

    # A branch can contain commits but still have an empty net diff.
    if [[ ! -s "$patch_file" ]]; then
        warn "SKIP $branch: net diff is empty."
        rm -f -- "$patch_file"
        ((EMPTY += 1))
        continue
    fi

    # ------------------------------------------------------------------------
    # Independent patch verification
    # ------------------------------------------------------------------------

    # Use a separate repository per branch. This avoids cross-branch
    # verification state and ensures every patch is tested on its own base.
    verify_dir="$VERIFY_ROOT/$branch"
    mkdir -p "$(dirname "$verify_dir")"

    "$GIT_BIN" init -q "$verify_dir"

    "$GIT_BIN" -C "$verify_dir" fetch -q --no-tags \
        "$SOURCE_GIT" "$source_ref"

    "$GIT_BIN" -C "$verify_dir" checkout -q --detach "$base_sha"

    "$GIT_BIN" -C "$verify_dir" apply --check "$patch_file" ||
        die "Patch for '$branch' cannot be applied to its merge-base."

    "$GIT_BIN" -C "$verify_dir" apply --index "$patch_file" ||
        die "Patch application failed for '$branch'."

    actual_tree="$(
        "$GIT_BIN" -C "$verify_dir" write-tree
    )"

    expected_tree="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            rev-parse "$source_sha^{tree}"
    )"

    if [[ "$actual_tree" != "$expected_tree" ]]; then
        printf '    Expected tree: %s\n' "$expected_tree" >&2
        printf '    Actual tree:   %s\n' "$actual_tree" >&2
        die "Patch verification failed for '$branch'."
    fi

    # Preserve branch hierarchy in the archive repository.
    relative_path="$ARCHIVE_DIR/$branch.diff"

    GENERATED_PATHS+=("$relative_path")
    GENERATED_BRANCHES+=("$branch")

    changed_files="$(
        "$GIT_BIN" --git-dir="$SOURCE_GIT" \
            diff --name-only "$base_sha" "$source_sha" |
            wc -l | tr -d '[:space:]'
    )"

    patch_bytes="$(
        wc -c <"$patch_file" | tr -d '[:space:]'
    )"

    info "VERIFIED $branch"
    printf '    Base:          %s\n' "$base_sha"
    printf '    Source:        %s\n' "$source_sha"
    printf '    Changed paths: %s\n' "$changed_files"
    printf '    Patch size:    %s bytes\n' "$patch_bytes"
    printf '    Archive path:  %s\n' "$relative_path"
done

info "Branch scan complete."
printf '    Generated: %s\n' "${#GENERATED_PATHS[@]}"
printf '    Skipped:   %s\n' "$SKIPPED"
printf '    Empty:     %s\n' "$EMPTY"

(("${#GENERATED_PATHS[@]}" > 0)) ||
    die "No non-empty verified patches were generated. Archive repository was not changed."

# ============================================================================
# Update archive repository
# ============================================================================

TARGET_DIR="$WORK_DIR/archive"

info "Cloning archive repository..."

"$GIT_BIN" clone \
    --branch "$TARGET_BRANCH" \
    --single-branch \
    "$ARCHIVE_URL" \
    "$TARGET_DIR" ||
    die "Cannot clone archive repository/branch. Check URL, branch and Git credentials."

# All branch patches have already passed verification.
# Copy and stage only the generated patch paths.
for i in "${!GENERATED_PATHS[@]}"; do
    relative_path="${GENERATED_PATHS[$i]}"
    branch="${GENERATED_BRANCHES[$i]}"

    mkdir -p "$TARGET_DIR/$(dirname "$relative_path")"

    cp -- \
        "$PATCH_ROOT/$branch.diff" \
        "$TARGET_DIR/$relative_path"

    "$GIT_BIN" -C "$TARGET_DIR" add -- "$relative_path"
done

# ============================================================================
# Commit and push
# ============================================================================

if [[ -n "$COMMIT_NAME" ]]; then
    "$GIT_BIN" -C "$TARGET_DIR" config user.name "$COMMIT_NAME"
fi

if [[ -n "$COMMIT_EMAIL" ]]; then
    "$GIT_BIN" -C "$TARGET_DIR" config user.email "$COMMIT_EMAIL"
fi

[[ -n "$("$GIT_BIN" -C "$TARGET_DIR" config user.name || true)" ]] ||
    die "Git user.name is not configured. Set COMMIT_NAME or configure Git."

[[ -n "$("$GIT_BIN" -C "$TARGET_DIR" config user.email || true)" ]] ||
    die "Git user.email is not configured. Set COMMIT_EMAIL or configure Git."

if "$GIT_BIN" -C "$TARGET_DIR" diff --cached --quiet; then
    info "All generated patches are already up to date. No commit or push needed."
    exit 0
fi

"$GIT_BIN" -C "$TARGET_DIR" commit \
    -m "Archive downstream patches for $UPSTREAM_REPO"

info "Pushing archive updates..."

"$GIT_BIN" -C "$TARGET_DIR" push \
    origin "HEAD:refs/heads/$TARGET_BRANCH"

printf '\n'
info "Archive completed successfully."
printf '    Source:   %s\n' "$SOURCE_REPO"
printf '    Upstream: %s\n' "$UPSTREAM_REPO"
printf '    Branches: %s\n' "${#GENERATED_BRANCHES[@]}"
printf '    Target:   %s/%s\n' "$TARGET_REPO" "$ARCHIVE_DIR"
printf '    Browse:   https://github.com/%s/tree/%s/%s\n' \
    "$TARGET_REPO" "$TARGET_BRANCH" "$ARCHIVE_DIR"
