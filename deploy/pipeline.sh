#!/usr/bin/env bash
# The deployment pipeline (the user, 2026-11-30: "build a ci/cd deployment pipeline where we could target
# micro and studio and later soon hopefully the super computer QA machine"). Kept in Media.Local/deploy
# until Media.Deploy exists.
#
# It does not replace the deploy scripts: each target's own script in Media.Docker still installs, migrates
# what it lists, and verifies. The pipeline is the ritual around them, the same for every target, in stages
# that can each be run alone:
#
#   plan       what runs on the target now, what is pinned in Media.Docker, what this run would deploy
#   preflight  the target answers over the internal network; every image's commit or tag is pushed
#   build      each media/* image the laptop lacks, built from its commit or tag in a clean worktree
#   pin        the target's ecosystem files and its script's IMAGES set to this run's images (no commit)
#   schema     read-only: the target's schema against Media.Schema's migrations; stops if it is behind
#   deploy     the target's own script (needs --yes, the user's go, and the pins committed and pushed)
#   verify     the target's own script's verify mode
#
# Usage (Git Bash on the laptop; plain bash on a Linux runner):
#   deploy/pipeline.sh micro plan
#   deploy/pipeline.sh studio plan preflight build pin schema --web da5f3f5
#   deploy/pipeline.sh micro build pin schema --release v1.8.5.1694 --web da5f3f5
#   deploy/pipeline.sh studio deploy verify --yes
#   deploy/pipeline.sh micro verify
#   deploy/pipeline.sh micro all --web <commit>      # plan..schema; then it stops for the commit and the go
#
# The rules it keeps (each the user's):
# - Deploys over the internal network only (2026-11-27): a target whose host is not 10.0.4.x is refused.
# - Images only from committed, pushed code: a commit on origin, a tag on origin; never the working copy.
# - No database backup, ever, without the user's go (2026-11-07); the schema stage only reads.
# - Migrations are not applied here: the micro's go by hand, STUDIO's are its script's re-runnable list.
# - Deploy only on the user's go: the deploy stage refuses without --yes.
# - Nothing is committed for you: a pin is committed under a DOCKER story, as every deploy is.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECTS="${PROJECTS:-$(cd "$HERE/../.." && pwd)}"
DOCKER_REPO="$PROJECTS/Media.Docker"
SCHEMA_REPO="$PROJECTS/Media.Schema"
LOGS="$HERE/logs"
APPS=(api worker web)
declare -A REPO_OF=([api]=Media.Api [worker]=Media.Worker [web]=Media.Web)

usage() { sed -n '/^# Usage/,/^# The rules/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }
say() { printf '\n== %s\n' "$*"; }
fail() { printf 'STOP: %s\n' "$*" >&2; exit 1; }

# --- Arguments ------------------------------------------------------------------------------------------
[ $# -ge 2 ] || usage
TARGET=$1; shift
STAGES=(); WANT_WEB=; WANT_RELEASE=; YES=no
while [ $# -gt 0 ]; do
  case "$1" in
    --web) WANT_WEB=$2; shift 2 ;;
    --release) WANT_RELEASE=$2; shift 2 ;;
    --yes) YES=yes; shift ;;
    all) STAGES+=(plan preflight build pin schema); shift ;;
    plan|preflight|build|pin|schema|deploy|verify) STAGES+=("$1"); shift ;;
    *) usage ;;
  esac
done

ENV_FILE="$HERE/targets/$TARGET.env"
[ -f "$ENV_FILE" ] || fail "no target '$TARGET' (targets: $(cd "$HERE/targets" && ls *.env | sed 's/\.env//' | tr '\n' ' '))"
PG_DB=media
# shellcheck source=/dev/null
. "$ENV_FILE"
[ "$ENABLED" = yes ] || fail "$NAME is not enabled yet: fill in $ENV_FILE"
[[ "$HOST" =~ ^[^@]+@10\.0\.4\.[0-9]+$ ]] || fail "$NAME's host $HOST is not on the internal network (10.0.4.x)"

# --- Helpers --------------------------------------------------------------------------------------------
# Docker on the laptop runs in WSL; on a Linux runner it is plain docker.
if command -v wsl >/dev/null 2>&1 && [ -z "${WSL_DISTRO_NAME:-}" ]; then
  dock() { MSYS_NO_PATHCONV=1 wsl -d Ubuntu -- docker "$@"; }
  dock_path() { local m; m=$(cygpath -m "$1"); echo "/mnt/$(echo "${m:0:1}" | tr 'A-Z' 'a-z')${m:2}"; }
else
  dock() { docker "$@"; }
  dock_path() { echo "$1"; }
fi
remote() { ssh -o BatchMode=yes -o ConnectTimeout=20 "${SSH_EXTRA[@]}" -i "$KEY" "$HOST" "$REMOTE_SHELL" | tr -d '\r'; }

# The images the target's script pins, and this run's: a --web or --release given, else what is pinned.
pinned_images() { grep -m1 '^IMAGES=(' "$DOCKER_REPO/$SCRIPT" | sed 's/^IMAGES=(//; s/)[[:space:]]*$//'; }
pinned_of() { pinned_images | tr ' ' '\n' | grep "^media/$1:" | cut -d: -f2; }
wanted_of() {
  case "$1" in
    web) echo "${WANT_WEB:-$(pinned_of web)}" ;;
    *) echo "${WANT_RELEASE:-$(pinned_of "$1")}" ;;
  esac
}
running_images() { echo "docker ps --format '{{.Names}} {{.Image}}' | grep -E '^media-(api|worker|web) ' | sort" | remote; }

# A tag must be on origin; a commit must be on one of origin's branches.
pushed() {
  local repo=$1 ref=$2
  git -C "$repo" cat-file -e "$ref^{commit}" 2>/dev/null || return 1
  if [[ "$ref" == v* ]]; then
    [ -n "$(git -C "$repo" ls-remote --tags origin "refs/tags/$ref")" ]
  else
    git -C "$repo" fetch -q origin 2>/dev/null || true
    [ -n "$(git -C "$repo" branch -r --contains "$ref" 2>/dev/null)" ]
  fi
}

# Builds media/<app>:<ref> from a clean worktree at that ref, its shared libraries at the commits the ref
# records, taken from the local clones (Build-BundleImages.ps1's recipe, MEDIA-61).
build_image() {
  local app=$1 ref=$2 repo="$PROJECTS/${REPO_OF[$1]}" tree
  tree="$(mktemp -d)/bundle-$app-$ref"
  git -C "$repo" worktree add --detach --quiet "$tree" "$ref"
  local ok=0
  (
    set -e
    git -C "$tree" config --file .gitmodules --get-regexp 'submodule\..*\.path' 2>/dev/null | while read -r _ sub; do
      local_git=$(git -C "$repo/$sub" rev-parse --absolute-git-dir)
      git -C "$tree" -c protocol.file.allow=always -c "submodule.$sub.url=$local_git" submodule update --init --quiet -- "$sub"
    done
    echo "building media/$app:$ref ..."
    dock build --quiet -t "media/$app:$ref" "$(dock_path "$tree")" | tail -1
  ) || ok=1
  git -C "$repo" worktree remove --force "$tree" 2>/dev/null || true
  [ $ok = 0 ] || fail "the build of media/$app:$ref failed"
}

# --- Stages ---------------------------------------------------------------------------------------------
stage_plan() {
  say "plan: $NAME ($HOST)"
  echo "running:"; running_images | sed 's/^/  /'
  printf '%-8s %-22s %-22s\n' app pinned "this run"
  for app in "${APPS[@]}"; do
    local p w; p=$(pinned_of "$app"); w=$(wanted_of "$app")
    printf '%-8s %-22s %-22s%s\n' "$app" "$p" "$w" "$([ "$p" = "$w" ] || echo '  <- changes')"
  done
  if [ "$SIGNS_OUT" = yes ] && ! running_images | grep -q "media/web:$(wanted_of web)\$"; then
    echo "note: this changes $NAME's web app, which signs everyone out"
  fi
}

stage_preflight() {
  say "preflight"
  [ "$(echo 'echo up' | remote)" = up ] || fail "$NAME does not answer at $HOST"
  echo "$NAME answers at $HOST"
  for app in "${APPS[@]}"; do
    local ref; ref=$(wanted_of "$app")
    pushed "$PROJECTS/${REPO_OF[$app]}" "$ref" || fail "${REPO_OF[$app]} $ref is not on origin: images come only from pushed commits and tags"
    echo "${REPO_OF[$app]} $ref is on origin"
  done
}

stage_build() {
  say "build"
  for app in "${APPS[@]}"; do
    local ref; ref=$(wanted_of "$app")
    if dock image inspect "media/$app:$ref" >/dev/null 2>&1; then echo "media/$app:$ref already built"; else build_image "$app" "$ref"; fi
  done
}

stage_pin() {
  say "pin"
  local changed=0
  for app in "${APPS[@]}"; do
    local p w; p=$(pinned_of "$app"); w=$(wanted_of "$app")
    [ "$p" != "$w" ] || continue
    changed=1
    sed -i "s#media/$app:$p#media/$app:$w#g" "$DOCKER_REPO/$SCRIPT" "${ECO_FILES[@]/#/$DOCKER_REPO/$ECO_DIR/}"
    # The web app's colophon shows the release's build, its last node (WEB-311): it follows the Api.
    [ "$app" != api ] || sed -i "s#Release__Build: '[0-9]*'#Release__Build: '${w##*.}'#" "${ECO_FILES[@]/#/$DOCKER_REPO/$ECO_DIR/}"
    echo "media/$app: $p -> $w"
  done
  [ $changed = 1 ] || { echo "already pinned"; return; }
  bash -n "$DOCKER_REPO/$SCRIPT"
  git -C "$DOCKER_REPO" diff --stat -- "$ECO_DIR" "$SCRIPT"
  echo "next: add a paragraph to $SCRIPT's header, then commit under a DOCKER story and push"
}

stage_schema() {
  say "schema (read-only)"
  local pg_repo cql_repo
  pg_repo=$(ls "$SCHEMA_REPO/postgres/migrations" | grep -oE '^[0-9]{6}' | sort -n | tail -1)
  cql_repo=$(ls "$SCHEMA_REPO/scylla/migrations" | grep -oE '^[0-9]{6}' | sort -n | tail -1)
  echo "Media.Schema: Postgres $pg_repo, Scylla $cql_repo"
  local behind=0
  if [ "$MIGRATIONS" = tracked ]; then
    local pg_at cql_at
    pg_at=$(echo "docker exec $PG_CONTAINER psql -U postgres -d $PG_DB -Atc 'select version from schema_migrations'" | remote)
    cql_at=$(echo "docker exec $SCYLLA_CONTAINER cqlsh -e 'select version from media_organizer.schema_migrations' | grep -oE '^ *[0-9]+' | tr -d ' '" | remote)
    echo "$NAME records: Postgres $pg_at, Scylla $cql_at"
    [ "$((10#$pg_repo))" -le "${pg_at:-0}" ] || { echo "  Postgres behind: apply $((pg_at + 1))..$((10#$pg_repo)) by hand, with the user's go"; behind=1; }
  else
    local listed; listed=$(grep -m1 '^PG_MIGRATIONS=(' "$DOCKER_REPO/$SCRIPT" | grep -oE '[0-9]{6}' | sort -n | tail -1)
    echo "$SCRIPT lists Postgres through $listed"
    [ "$listed" = "$pg_repo" ] || { echo "  Postgres behind: add $((10#$listed + 1))..$((10#$pg_repo)) to PG_MIGRATIONS (check each is re-runnable)"; behind=1; }
  fi
  # Scylla, by what is there: every table a migration creates. (The micro's record lags its hand-applied
  # migrations, and STUDIO keeps none.) STUDIO never takes 000022-000025 (SCHEMA-74).
  local tables; tables=$(echo "docker exec $SCYLLA_CONTAINER cqlsh -e \"select table_name from system_schema.tables where keyspace_name='media_organizer'\"" | remote)
  for f in "$SCHEMA_REPO"/scylla/migrations/*.up.cql; do
    local n t; n=$(basename "$f" | cut -c1-6)
    [ "$NAME" != studio ] || [[ ! "$n" =~ ^0000(22|23|24|25)$ ]] || continue
    for t in $(grep -oiE 'CREATE TABLE IF NOT EXISTS media_organizer\.[a-z_]+' "$f" | awk -F. '{print $2}'); do
      grep -qw "$t" <<<"$tables" || { echo "  Scylla $n: media_organizer.$t is missing"; behind=1; }
    done
  done
  [ $behind = 0 ] || fail "$NAME's schema is behind; nothing was changed"
  echo "$NAME's schema has every table and migration this release needs"
}

stage_deploy() {
  say "deploy"
  [ "$YES" = yes ] || fail "deploy runs only on the user's go: add --yes"
  [ -z "$(git -C "$DOCKER_REPO" status --porcelain -- "$ECO_DIR" "$SCRIPT")" ] || fail "the pins in Media.Docker are not committed"
  [ -z "$(git -C "$DOCKER_REPO" log --oneline '@{u}..HEAD' 2>/dev/null)" ] || fail "Media.Docker has commits not pushed"
  for app in "${APPS[@]}"; do
    local ref; ref=$(wanted_of "$app")
    [ "$ref" = "$(pinned_of "$app")" ] || fail "media/$app:$ref is not what $SCRIPT pins: run pin, then commit"
  done
  mkdir -p "$LOGS"
  local log; log="$LOGS/$NAME-$(date -u +%Y%m%dT%H%M%SZ).log"
  echo "running $SCRIPT (log: $log) ..."
  if (cd "$DOCKER_REPO" && bash "$SCRIPT") >"$log" 2>&1; then tail -15 "$log"; else tail -30 "$log"; fail "$SCRIPT failed: see $log"; fi
  [ "$SIGNS_OUT" != yes ] || echo "note: sign-ins on $NAME were cleared; reload before signing in"
}

stage_verify() {
  say "verify"
  local out
  out=$(cd "$DOCKER_REPO" && bash "$SCRIPT" verify 2>&1) || { echo "$out" | tail -30; fail "verify failed"; }
  echo "$out" | tail -20
  running_images | sed 's/^/  /'
}

for stage in "${STAGES[@]}"; do "stage_$stage"; done
