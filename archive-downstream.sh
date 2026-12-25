```bash
#!/usr/bin/env bash
#
# archive-downstream.sh
#
# ============================================================================
# Downstream-only Patch Archiver
# ============================================================================
#
# PURPOSE
#
#   Archive the consolidated net difference of a GitHub fork relative to
#   its upstream repository as one Git-compatible patch.
#
#   The script is intended to be run from a local clone of the downstream
#   GitHub repository. It:
#
#     1. Identifies the source repository and its upstream.
#     2. Resolves the source and upstream branches.
#     3. Optionally queries GitHub Compare API for ahead/behind statistics.
#     4. Fetches both branches into an isolated temporary bare repository.
#     5. Finds their common ancestor using git merge-base.
#     6. Generates one binary-capable net diff.
#     7. Applies the patch in a separate temporary repository.
#     8. Verifies that the reconstructed Git tree exactly matches the
#        source branch.
#     9. Updates only the corresponding patch in the archive repository.
#    10. Commits and pushes the archive update.
#
#   The source repository is never modified by this script.
#
# ============================================================================
# USAGE
# ============================================================================
#
#   Default:
#
#     cd /path/to/your/fork
#     bash archive-downstream.sh
#
#   The script uses:
#
#     - Git for repository operations.
#     - GitHub CLI (gh) for GitHub API access by default.
#     - jq for JSON parsing.
#     - Git's configured credential helper / SSH agent for clone and push.
#
#   Before running:
#
#     - Ensure the source repository is a full clone, not a shallow clone.
#     - Ensure its working tree is clean.
#     - Push the downstream commits you want to archive to GitHub.
#     - Ensure Git can read the source and upstream repositories.
#     - Ensure Git can clone and push to the archive repository.
#     - Ensure the archive target branch already exists.
#
#   For Git Bash users:
#
#     gh auth login
#     gh auth setup-git
#
#   Then run the script from the fork's working directory.
#
# ============================================================================
# CONFIGURATION
# ============================================================================
#
# SOURCE_REPO:
#   GitHub repository in owner/repo format.
#   Empty means infer it from SOURCE_REMOTE's URL.
#
# SOURCE_REMOTE:
#   Remote name for the local source checkout.
#   Used only to infer SOURCE_REPO when SOURCE_REPO is empty.
#
# UPSTREAM_URL:
#   Upstream Git URL.
#   Empty means detect the direct GitHub fork parent using the GitHub API.
#   This is the direct parent, not necessarily the root of a fork network.
#
# SOURCE_BRANCH / UPSTREAM_BRANCH:
#   Branches to compare.
#   Empty means use the repositories' default branches from GitHub metadata.
#   If explicitly set, the corresponding default-branch lookup is skipped.
#
# TARGET_REPO:
#   Archive repository in owner/repo format.
#
# TARGET_BRANCH:
#   Existing branch in the archive repository.
#
# TARGET_URL:
#   Optional explicit Git URL for the archive repository.
#   Empty means use https://github.com/TARGET_REPO.git.
#
# GITHUB_BACKEND:
#   "gh"  - use GitHub CLI for API requests (default).
#   "api" - use curl and GitHub REST API directly.
#
# GITHUB_API_URL:
#   REST API base URL.
#   GitHub.com default: https://api.github.com
#   GitHub Enterprise example: https://github.example.com/api/v3
#
# API_TOKEN:
#   Optional REST API token.
#   By default, reads GH_TOKEN or GITHUB_TOKEN from the environment.
#   This token is used for API requests only.
#   Git clone/push authentication is handled separately by Git.
#
# COMMIT_NAME / COMMIT_EMAIL:
#   Optional commit identity for the archive repository.
#   Empty means use the existing Git configuration.
#
# ============================================================================
# GIT COMPARISON MODEL
# ============================================================================
#
#   Suppose the histories look like this:
#
#                   D---E  upstream/main
#                  /
#     A---B-------C
#          \
#           F---G        fork/main
#
#   The common ancestor is B.
#
#   The desired patch represents:
#
#       B -> G
#
#   It must NOT represent:
#
#       E -> G
#
#   Otherwise, upstream-only changes D and E would incorrectly appear as
#   downstream deletions.
#
#   GitHub's ahead_by / behind_by values describe commit comparison.
#   They are useful reporting information, but they are not patch contents.
#
#   The actual patch base is determined by:
#
#       git merge-base upstream source
#
#   The final patch is a net file-state difference, not a concatenation
#   of individual commit patches. It does not preserve commit boundaries,
#   authors, messages, or original history.
#
# ============================================================================
# PATCH FORMAT AND LIMITATIONS
# ============================================================================
#
#   The patch is generated using:
#
#       git diff --binary --full-index
#
#   This supports:
#
#     - Text files
#     - Binary files
#     - Added and deleted files
#     - Renames
#     - File mode changes
#     - Symbolic links
#
#   Limitations:
#
#     - Git LFS: only the pointer file is included, not the LFS object.
#     - Submodules: gitlink changes are rejected because the patch does not
#       contain the submodule repository contents.
#     - Git history: original commits, authors, timestamps, and messages
#       are not preserved.
#     - Unrelated histories: no common ancestor means the script stops.
#     - Shallow clones: rejected because complete ancestry is required.
#
#   An empty net diff is treated as an error. This prevents an empty result
#   from replacing an existing archived patch.
#
# ============================================================================
# ARCHIVE LAYOUT
# ============================================================================
#
#   The upstream repository owner/repo is converted into one directory:
#
#       apache/couchdb -> apache|couchdb
#       microsoft/vscode -> microsoft|vscode
#
#   The patch is always named main.patch:
#
#       downstream-only-patches/
#       ├── README.md
#       ├── archive-downstream.sh
#       ├── apache|couchdb/
#       │   └── main.patch
#       └── microsoft|vscode/
#           └── main.patch
#
#   The script only updates the patch belonging to the current upstream.
#   It does not delete other project directories or files.
#
# ============================================================================
# SAFETY
# ============================================================================
#
#   - The source working tree must be clean.
#   - Source and upstream fetches happen in a temporary bare repository.
#   - Patch verification happens in another temporary repository.
#   - No source branch, tag, remote-tracking ref, or local ref is modified.
#   - An empty patch is never published.
#   - A patch that cannot reproduce the exact source tree is never published.
#   - Only README.md (if newly created) and the relevant patch are staged.
#   - The script does not delete the source fork.
#   - The script does not force-push.
#
# ============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# ============================================================================
# User configuration
# ============================================================================

SOURCE_REPO=""
SOURCE_REMOTE="origin"

UPSTREAM_URL=""

SOURCE_BRANCH=""
UPSTREAM_BRANCH=""

TARGET_REPO="takomitkm/downstream-only-patches"
TARGET_BRANCH="main"
TARGET_URL=""

GITHUB_BACKEND="gh"
GITHUB_API_URL="https://api.github.com"

GH_BIN="gh"
GIT_BIN="git"
CURL_BIN="curl"
JQ_BIN="jq"

API_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

COMMIT_NAME=""
COMMIT_EMAIL=""

# ============================================================================
# Internal helpers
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

cleanup() {
    if [[ -n "${WORK_DIR:-}" && -d "${WORK_DIR:-}" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

on_error() {
    local exit_code=$?
    printf 'ERROR: unexpected failure at line %s (exit code %s).\n' \
        "${BASH_LINENO[0]:-unknown}" "$exit_code" >&2
    exit "$exit_code"
}

# Extract owner/repo from a GitHub-style Git URL.
#
# Supported examples:
#
#   https://github.com/apache/couchdb.git
#   https://github.com/apache/couchdb
#   git@github.com:apache/couchdb.git
#   ssh://git@github.com/apache/couchdb.git
#   https://github.example.com/apache/couchdb.git
#   ssh://git@github.example.com/apache/couchdb.git
#
# This function intentionally rejects non-GitHub-style URLs.
repo_from_url() {
    local url="${1%.git}"
    local suffix=""

    url="${url%%\?*}"
    url="${url%%#*}"

    if [[ "$url" =~ ^https?://[^/]+/([^/]+/[^/]+)$ ]]; then
        suffix="${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^ssh://git@[^/]+/([^/]+/[^/]+)$ ]]; then
        suffix="${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^git@[^:]+:([^/]+/[^/]+)$ ]]; then
        suffix="${BASH_REMATCH[1]}"
    else
        die "Unsupported Git repository URL: $1"
    fi

    [[ "$suffix" != */*/* ]] ||
        die "Unexpected repository URL format: $1"

    [[ "$suffix" != */ ]] ||
        die "Repository URL has an invalid trailing slash: $1"

    printf '%s\n' "$suffix"
}

# Read one GitHub REST API endpoint.
#
# Both backends return raw JSON.
# API authentication is independent from Git clone/push authentication.
api_get() {
    local endpoint="${1#/}"
    local api_base="${GITHUB_API_URL%/}"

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
                "$api_base/$endpoint"
            ;;
        *)
            die "GITHUB_BACKEND must be 'gh' or 'api'."
            ;;
    esac
}

# Extract a required JSON value.
json_field() {
    local json="$1"
    local expression="$2"

    "$JQ_BIN" -er "$expression" <<<"$json"
}

# Resolve a branch from an explicitly configured value or API metadata.
resolve_branch() {
    local configured="$1"
    local json="$2"
    local description="$3"

    if [[ -n "$configured" ]]; then
        printf '%s\n' "$configured"
        return 0
    fi

    json_field "$json" '.default_branch' ||
        die "Cannot determine $description default branch. Set it explicitly."
}

# ============================================================================
# Initial checks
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

[[ "$TARGET_REPO" == */* && "$TARGET_REPO" != */*/* ]] ||
    die "TARGET_REPO must be in owner/repo format."

[[ -n "$TARGET_BRANCH" ]] ||
    die "TARGET_BRANCH cannot be empty."

"$GIT_BIN" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    die "Run this script inside a Git working tree."

SOURCE_ROOT=$("$GIT_BIN" rev-parse --show-toplevel)
cd "$SOURCE_ROOT"

# Check the entire source working tree, including untracked files.
if [[ -n "$("$GIT_BIN" status --porcelain)" ]]; then
    die "Source working tree is not clean. Commit, stash, or discard local changes first."
fi

if [[ "$("$GIT_BIN" rev-parse --is-shallow-repository)" == "true" ]]; then
    die "Source checkout is shallow. Use a full clone before running this script."
fi

SOURCE_REMOTE_URL=$("$GIT_BIN" remote get-url "$SOURCE_REMOTE" 2>/dev/null) ||
    die "Cannot read remote '$SOURCE_REMOTE'."

if [[ -z "$SOURCE_REPO" ]]; then
    SOURCE_REPO=$(repo_from_url "$SOURCE_REMOTE_URL")
fi

[[ "$SOURCE_REPO" == */* && "$SOURCE_REPO" != */*/* ]] ||
    die "SOURCE_REPO must be in owner/repo format."

info "Source repository: $SOURCE_REPO"

# ============================================================================
# Resolve source repository metadata
# ============================================================================

SOURCE_JSON=""

# Metadata is needed if either the source branch or automatic parent
# detection needs information from GitHub.
if [[ -z "$SOURCE_BRANCH" || -z "$UPSTREAM_URL" ]]; then
    info "Reading source repository metadata..."

    SOURCE_JSON=$(api_get "repos/$SOURCE_REPO") ||
        die "Cannot read source repository metadata. Check the repository name, API access, and authentication."
fi

if [[ -z "$SOURCE_BRANCH" ]]; then
    SOURCE_BRANCH=$(resolve_branch "" "$SOURCE_JSON" "source")
fi

[[ -n "$SOURCE_BRANCH" ]] ||
    die "SOURCE_BRANCH cannot be empty."

# ============================================================================
# Resolve upstream
# ============================================================================

if [[ -z "$UPSTREAM_URL" ]]; then
    info "Detecting the direct GitHub fork parent..."

    UPSTREAM_URL=$(json_field "$SOURCE_JSON" '.parent.clone_url // empty') ||
        die "No GitHub fork parent found. Set UPSTREAM_URL explicitly."

    [[ -n "$UPSTREAM_URL" ]] ||
        die "No GitHub fork parent found. Set UPSTREAM_URL explicitly."
fi

UPSTREAM_REPO=$(repo_from_url "$UPSTREAM_URL")

info "Upstream repository: $UPSTREAM_REPO"

# Only query upstream metadata when the default branch is required.
if [[ -z "$UPSTREAM_BRANCH" ]]; then
    info "Reading upstream repository metadata..."

    UPSTREAM_JSON=$(api_get "repos/$UPSTREAM_REPO") ||
        die "Cannot read upstream metadata. Set UPSTREAM_BRANCH explicitly if you already know the branch."

    UPSTREAM_BRANCH=$(resolve_branch "" "$UPSTREAM_JSON" "upstream")
fi

[[ -n "$UPSTREAM_BRANCH" ]] ||
    die "UPSTREAM_BRANCH cannot be empty."

info "Source branch:   $SOURCE_BRANCH"
info "Upstream branch: $UPSTREAM_BRANCH"

# ============================================================================
# Optional GitHub Compare API report
# ============================================================================

# GitHub Compare API accepts a fork owner as the cross-repository head:
#
#   repos/UPSTREAM_OWNER/UPSTREAM_REPO/compare/BASE...FORK_OWNER:BRANCH
#
# Do not use FORK_OWNER/FORK_REPO:BRANCH here. The slash in owner/repo
# would be interpreted as another URL path segment.
#
# This API result is reporting information only. It does not determine
# the patch base or patch contents.
#
# If the API does not support the comparison or the request fails, the
# script continues using Git's locally calculated merge-base.

info "Querying GitHub Compare API..."

UPSTREAM_OWNER="${UPSTREAM_REPO%%/*}"
SOURCE_OWNER="${SOURCE_REPO%%/*}"

COMPARE_ENDPOINT="repos/$UPSTREAM_REPO/compare/$UPSTREAM_BRANCH...$SOURCE_OWNER:$SOURCE_BRANCH"

if COMPARE_JSON=$(api_get "$COMPARE_ENDPOINT" 2>/dev/null); then
    AHEAD_BY=$("$JQ_BIN" -r '.ahead_by // "unknown"' <<<"$COMPARE_JSON")
    BEHIND_BY=$("$JQ_BIN" -r '.behind_by // "unknown"' <<<"$COMPARE_JSON")

    printf '    GitHub ahead:  %s commits\n' "$AHEAD_BY"
    printf '    GitHub behind: %s commits\n' "$BEHIND_BY"
else
    warn "GitHub Compare API unavailable. Continuing with Git merge-base."
fi

# ============================================================================
# Create isolated temporary repositories
# ============================================================================

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/downstream-archive.XXXXXXXX") ||
    die "Cannot create temporary directory."

SOURCE_GIT="$WORK_DIR/source.git"
VERIFY_DIR="$WORK_DIR/verify"
PATCH_FILE="$WORK_DIR/main.patch"

"$GIT_BIN" init --bare "$SOURCE_GIT" >/dev/null

# Fetch only the two requested branches.
# No refs or objects are written into the user's source repository.
info "Fetching source and upstream branches..."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags \
    "$SOURCE_REMOTE_URL" \
    "+refs/heads/$SOURCE_BRANCH:refs/archive/source" ||
    die "Cannot fetch source branch. Check the source Git URL and credentials."

"$GIT_BIN" --git-dir="$SOURCE_GIT" fetch --no-tags \
    "$UPSTREAM_URL" \
    "+refs/heads/$UPSTREAM_BRANCH:refs/archive/upstream" ||
    die "Cannot fetch upstream branch. Check the upstream URL and credentials."

SOURCE_SHA=$("$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse refs/archive/source)
UPSTREAM_SHA=$("$GIT_BIN" --git-dir="$SOURCE_GIT" rev-parse refs/archive/upstream)

info "Source commit:   $SOURCE_SHA"
info "Upstream commit: $UPSTREAM_SHA"

# ============================================================================
# Find the common ancestor
# ============================================================================

BASE_SHA=$("$GIT_BIN" --git-dir="$SOURCE_GIT" \
    merge-base refs/archive/upstream refs/archive/source) ||
    die "No common ancestor exists between source and upstream."

info "Common ancestor: $BASE_SHA"

AHEAD_GIT=$("$GIT_BIN" --git-dir="$SOURCE_GIT" \
    rev-list --count "$UPSTREAM_SHA..$SOURCE_SHA")

printf '    Git-only ahead count: %s commits\n' "$AHEAD_GIT"

# ============================================================================
# Detect submodule changes
# ============================================================================

# Git submodules are represented by gitlink entries (mode 160000).
# A normal patch does not contain the contents of the referenced repository.
#
# Reject any changed gitlink rather than publishing a patch that might appear
# complete but cannot reproduce the intended repository state independently.

RAW_DIFF=$("$GIT_BIN" --git-dir="$SOURCE_GIT" \
    diff --raw --no-abbrev "$BASE_SHA" "$SOURCE_SHA")

if grep -Eq '^:[0-7]{6} 160000 |^:160000 [0-7]{6} ' <<<"$RAW_DIFF"; then
    die "Submodule (gitlink) changes detected. This archive format does not include submodule contents."
fi

# ============================================================================
# Generate the net patch
# ============================================================================

info "Generating binary-capable net patch..."

"$GIT_BIN" --git-dir="$SOURCE_GIT" \
    diff --binary --full-index --no-ext-diff \
    "$BASE_SHA" "$SOURCE_SHA" -- >"$PATCH_FILE"

if [[ ! -s "$PATCH_FILE" ]]; then
    die "The net diff is empty. No patch will be archived or used to overwrite an existing patch."
fi

CHANGED_FILES=$("$GIT_BIN" --git-dir="$SOURCE_GIT" \
    diff --name-only "$BASE_SHA" "$SOURCE_SHA" |
    wc -l | tr -d '[:space:]')

PATCH_SIZE=$(wc -c <"$PATCH_FILE" | tr -d '[:space:]')

printf '    Changed paths: %s\n' "$CHANGED_FILES"
printf '    Patch size:    %s bytes\n' "$PATCH_SIZE"

# ============================================================================
# Validate patch applicability and exact tree equivalence
# ============================================================================

# Use a separate ordinary repository rather than relying on worktree behavior
# from a bare repository.
#
# Fetch the source ref from the isolated bare repository. The common ancestor
# is reachable from the source commit, so its objects are available locally.

info "Preparing isolated patch verification repository..."

"$GIT_BIN" init "$VERIFY_DIR" >/dev/null

"$GIT_BIN" -C "$VERIFY_DIR" fetch --no-tags \
    "$SOURCE_GIT" refs/archive/source ||
    die "Cannot fetch source objects into the verification repository."

"$GIT_BIN" -C "$VERIFY_DIR" checkout --detach "$BASE_SHA" >/dev/null ||
    die "Cannot check out the common ancestor in the verification repository."

info "Checking patch applicability..."

"$GIT_BIN" -C "$VERIFY_DIR" apply --check "$PATCH_FILE" ||
    die "git apply --check failed."

info "Applying patch to the verification index and working tree..."

"$GIT_BIN" -C "$VERIFY_DIR" apply --index "$PATCH_FILE" ||
    die "git apply failed."

VERIFIED_TREE=$("$GIT_BIN" -C "$VERIFY_DIR" write-tree)

EXPECTED_TREE=$("$GIT_BIN" --git-dir="$SOURCE_GIT" \
    rev-parse "$SOURCE_SHA^{tree}")

if [[ "$VERIFIED_TREE" != "$EXPECTED_TREE" ]]; then
    printf '    Expected tree: %s\n' "$EXPECTED_TREE" >&2
    printf '    Actual tree:   %s\n' "$VERIFIED_TREE" >&2
    die "Patch validation failed: applying the patch did not reproduce the source tree."
fi

info "Patch validation passed: reconstructed tree exactly matches source."

# ============================================================================
# Prepare archive repository
# ============================================================================

if [[ -n "$TARGET_URL" ]]; then
    ARCHIVE_URL="$TARGET_URL"
else
    ARCHIVE_URL="https://github.com/$TARGET_REPO.git"
fi

# Convert owner/repo into one directory name.
# Example: apache/couchdb -> apache|couchdb
ARCHIVE_DIR="${UPSTREAM_REPO/\//|}"
PATCH_RELATIVE_PATH="$ARCHIVE_DIR/main.patch"

TARGET_DIR="$WORK_DIR/archive"

info "Cloning archive repository: $TARGET_REPO"

"$GIT_BIN" clone --branch "$TARGET_BRANCH" --single-branch \
    "$ARCHIVE_URL" "$TARGET_DIR" ||
    die "Cannot clone target repository/branch. Check TARGET_URL, TARGET_BRANCH, and Git authentication."

cd "$TARGET_DIR"

mkdir -p "$ARCHIVE_DIR"

cp -- "$PATCH_FILE" "$PATCH_RELATIVE_PATH"

# Create a minimal README only if it does not already exist.
# Existing README content is never overwritten.
if [[ ! -f README.md ]]; then
    cat >README.md <<'README'
# Downstream-only patches

This repository stores consolidated patches containing the net downstream
changes of GitHub repositories relative to their common ancestors with
upstream repositories.

## Layout

Each upstream repository is represented by one directory:

`owner/repo` becomes `owner|repo`.

The consolidated patch is stored as:

`owner|repo/main.patch`

## Applying a patch

Check out the intended common-ancestor commit first, then apply the patch:

```bash
git apply --check main.patch
git apply main.patch
```

The patch is a consolidated file-state diff, not a commit series. It does not
preserve original commit boundaries, authors, or commit messages.

Binary Git changes are represented using Git's binary patch format.
Git LFS objects are not embedded. Submodule changes are not archived.
README
fi

# ============================================================================
# Commit and push
# ============================================================================

# Stage only the README and the current project's patch.
# Other files and other projects in the archive repository are untouched.
"$GIT_BIN" add -- README.md "$PATCH_RELATIVE_PATH"

if "$GIT_BIN" diff --cached --quiet; then
    info "Archive is already up to date. No commit or push is needed."
    exit 0
fi

if [[ -n "$COMMIT_NAME" ]]; then
    "$GIT_BIN" config user.name "$COMMIT_NAME"
fi

if [[ -n "$COMMIT_EMAIL" ]]; then
    "$GIT_BIN" config user.email "$COMMIT_EMAIL"
fi

if [[ -z "$("$GIT_BIN" config user.name || true)" ]]; then
    die "Git user.name is not configured. Configure it or set COMMIT_NAME."
fi

if [[ -z "$("$GIT_BIN" config user.email || true)" ]]; then
    die "Git user.email is not configured. Configure it or set COMMIT_EMAIL."
fi

"$GIT_BIN" commit -m "Archive downstream patch for $UPSTREAM_REPO"

info "Pushing archive update..."

# Normal push only. No force push is performed.
"$GIT_BIN" push origin "HEAD:refs/heads/$TARGET_BRANCH"

printf '\n'
info "Archive completed successfully."

printf '    Source:   %s (%s)\n' "$SOURCE_REPO" "$SOURCE_BRANCH"
printf '    Upstream: %s (%s)\n' "$UPSTREAM_REPO" "$UPSTREAM_BRANCH"
printf '    Base:     %s\n' "$BASE_SHA"
printf '    Target:   %s/%s\n' "$TARGET_REPO" "$PATCH_RELATIVE_PATH"
printf '    URL:      https://github.com/%s/blob/%s/%s\n' 
    "$TARGET_REPO" "$TARGET_BRANCH" "$PATCH_RELATIVE_PATH"
```
