#!/usr/bin/env bash
#
# Build every target listed in ./build.yaml locally and drop the artifacts in
# ./firmware/ -- using the same container image as .github/workflows/build.yml,
# so the result is identical to what GitHub Actions produces.
#
# Usage:
#   ./build.sh                  # build every entry in build.yaml
#   ./build.sh corne_right      # only entries whose artifact-name matches
#   ./build.sh --clean          # pristine builds (ignore cached build dirs)
#   ./build.sh --update         # force `west update` (fetch newer ZMK/zephyr)
#
# Requirements: docker or podman (no local Zephyr toolchain needed).
#
# Everything heavy is cached under ./.zmk/ (already gitignored):
#   .zmk/ws     west workspace: zmk + zephyr + west modules
#   .zmk/build  one incremental build dir per target
# Delete .zmk/ to start from scratch.
#
set -euo pipefail

REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
IMAGE=${ZMK_IMAGE:-zmkfirmware/zmk-build-arm:stable}
CONTAINER=${ZMK_CONTAINER:-$(command -v docker || command -v podman || true)}

CLEAN=0
UPDATE=0
FILTER=()

while [ $# -gt 0 ]; do
    case "$1" in
        -c | --clean) CLEAN=1 ;;
        -u | --update) UPDATE=1 ;;
        -h | --help) sed -n '2,25p' "$0"; exit 0 ;;
        -*) echo "build.sh: unknown option: $1" >&2; exit 2 ;;
        *) FILTER+=("$1") ;;
    esac
    shift
done

if [ -z "$CONTAINER" ]; then
    echo "build.sh: neither docker nor podman found in PATH" >&2
    exit 1
fi

if ! "$CONTAINER" image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "==> Pulling $IMAGE (first run only, ~1.5 GB)"
    "$CONTAINER" pull "$IMAGE"
fi

exec "$CONTAINER" run --rm -i \
    -v "$REPO_DIR:$REPO_DIR" \
    -w "$REPO_DIR" \
    -e REPO_DIR="$REPO_DIR" \
    -e CLEAN="$CLEAN" \
    -e UPDATE="$UPDATE" \
    -e FILTER="${FILTER[*]:-}" \
    -e HOME=/tmp/zmk-home \
    "$IMAGE" bash -s <<'INNER'
set -euo pipefail

WS="$REPO_DIR/.zmk/ws"
BUILD_ROOT="$REPO_DIR/.zmk/build"
OUT="$REPO_DIR/firmware"

log() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }

mkdir -p "$WS" "$BUILD_ROOT" "$OUT" "$HOME"

# ---------------------------------------------------------------------------
# 1. Copy the config repo into the west workspace.
#    west.yml declares `self: path: config`, and boards/shields live at the
#    repo root, so the repo is used as the ZMK module (ZMK_EXTRA_MODULES).
# ---------------------------------------------------------------------------
log "Syncing config/ into west workspace"
rm -rf "$WS/config"
mkdir -p "$WS/config"
cp -a "$REPO_DIR/config/." "$WS/config/"

# ---------------------------------------------------------------------------
# 2. west workspace: init once, update only when needed (cached in .zmk/ws)
# ---------------------------------------------------------------------------
cd "$WS"

if [ ! -d .west ]; then
    log "Initializing west workspace"
    west init -l config
fi

if [ "$UPDATE" = 1 ] || [ ! -d zmk ]; then
    log "west update (first run / --update: takes a few minutes)"
    west update --fetch-opt=--filter=tree:0
fi

west zephyr-export

# ---------------------------------------------------------------------------
# 3. Turn build.yaml into a tab separated build list
# ---------------------------------------------------------------------------
log "Reading $REPO_DIR/build.yaml"

python3 - "$REPO_DIR/build.yaml" >"$WS/matrix.tsv" <<'PY'
import sys
import yaml

data = yaml.safe_load(open(sys.argv[1])) or {}
entries = data.get("include") or []
if not entries:
    boards = data.get("board") or []
    shields = data.get("shield") or [""]
    entries = [{"board": b, "shield": s} for b in boards for s in shields]

for entry in entries:
    board = entry.get("board")
    if not board or not isinstance(board, str):
        continue
    shield = entry.get("shield") or ""
    name = entry.get("artifact-name")
    if not name:
        name = f"{shield}-{board}-zmk" if shield else f"{board}-zmk"
    print(
        "\t".join(
            [
                name,
                board,
                shield,
                entry.get("cmake-args") or "",
                entry.get("snippet") or "",
            ]
        )
    )
PY

if [ ! -s "$WS/matrix.tsv" ]; then
    echo "build.sh: no buildable entries found in build.yaml" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# 4. Build each target and copy the result into ./firmware/
# ---------------------------------------------------------------------------
ok=0
failed=0

while IFS=$'\t' read -r artifact board shield cmake_args snippet; do
    [ -n "$artifact" ] || continue

    if [ -n "${FILTER:-}" ] && [[ " $FILTER " != *" $artifact "* ]]; then
        continue
    fi

    log "Building $artifact  ($board${shield:+, shield=$shield})"

    args=(-s zmk/app -d "$BUILD_ROOT/$artifact" -b "$board")
    if [ -n "$snippet" ]; then
        args+=(-S "$snippet")
    fi
    if [ "$CLEAN" = 1 ]; then
        args+=(-p always)
    fi

    # ZMK_CONFIG points at the copied keymap/conf files, ZMK_EXTRA_MODULES at
    # the repo root so boards/shields/corne_dongle is picked up.
    args+=(-- -DZMK_CONFIG="$WS/config" -DZMK_EXTRA_MODULES="$REPO_DIR")
    if [ -n "$shield" ]; then
        args+=(-DSHIELD="$shield")
    fi
    # shellcheck disable=SC2206
    extra=($cmake_args)
    args+=("${extra[@]}")

    if west build "${args[@]}"; then
        src=""
        for ext in uf2 hex bin; do
            if [ -f "$BUILD_ROOT/$artifact/zephyr/zmk.$ext" ]; then
                src="$BUILD_ROOT/$artifact/zephyr/zmk.$ext"
                break
            fi
        done
        if [ -n "$src" ]; then
            cp -f "$src" "$OUT/$artifact.${src##*.}"
            printf '    -> firmware/%s.%s\n' "$artifact" "${src##*.}"
            ok=$((ok + 1))
        else
            echo "    !! build produced no zmk.uf2/hex/bin" >&2
            failed=$((failed + 1))
        fi
    else
        echo "    !! build failed: $artifact" >&2
        failed=$((failed + 1))
    fi
done <"$WS/matrix.tsv"

log "Done: $ok built, $failed failed"
printf 'Firmware in %s:\n' "$OUT"
ls -1 "$OUT"

[ "$failed" -eq 0 ]
INNER
