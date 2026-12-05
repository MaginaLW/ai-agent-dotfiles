#!/bin/sh
set -eu

CANONICAL_SKILLS='ds-flash-guardrails ds-flash-impact-check ds-flash-code-review ds-flash-scoped-checks ds-flash-simplify ds-flash-trim-cot'

usage() {
    cat <<'EOF'
Usage: install.sh (--target <dir> | --preset <project-agents|user-agents|codex|dsh>) [--apply] [--help]

Installs or updates the deepseek-flash-1017 offline skill pack into a target skills root.
Defaults to DryRun (zero writes). Pass --apply to write changes.

Presets:
  project-agents  ./.agents/skills
  user-agents     ~/.agents/skills
  codex           ~/.codex/skills
  dsh             ~/.dsh/skills
EOF
}

die() {
    printf 'ERROR: %s\n' "$1" >&2
    exit 1
}

detect_hash_tool() {
    if command -v sha256sum >/dev/null 2>&1; then
        HASH_TOOL='sha256sum'
    elif command -v shasum >/dev/null 2>&1; then
        HASH_TOOL='shasum'
    elif command -v cksum >/dev/null 2>&1; then
        HASH_TOOL='cksum'
    else
        die 'No supported checksum tool found (tried sha256sum, shasum, cksum).'
    fi
}

hash_file() {
    hf_path="$1"
    case "$HASH_TOOL" in
        sha256sum)
            sha256sum "$hf_path" | awk '{print $1}'
            ;;
        shasum)
            shasum -a 256 "$hf_path" | awk '{print $1}'
            ;;
        cksum)
            cksum "$hf_path" | awk '{print $1 ":" $2}'
            ;;
        *)
            die "Unsupported hash tool: $HASH_TOOL"
            ;;
    esac
}

assert_no_symlinks_in_dir() {
    ans_dir="$1"
    if [ -L "$ans_dir" ]; then
        die "Refusing symlinked directory: $ans_dir"
    fi
    if [ -e "$ans_dir" ] && [ ! -d "$ans_dir" ]; then
        die "Expected directory but found non-directory: $ans_dir"
    fi
    if [ -d "$ans_dir" ]; then
        ans_found=$(find "$ans_dir" -type l)
        if [ -n "$ans_found" ]; then
            die "Refusing symlink inside directory tree: $ans_dir"
        fi
    fi
}

dir_manifest() {
    dm_dir="$1"
    (
        cd "$dm_dir"
        LC_ALL=C find . -type f | LC_ALL=C sort | while IFS= read -r dm_rel; do
            dm_hash=$(hash_file "$dm_rel")
            printf '%s:%s\n' "$dm_rel" "$dm_hash"
        done
    )
}

TARGET=''
PRESET=''
APPLY=0
TARGET_SET=0
PRESET_SET=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            [ "$#" -ge 2 ] || die 'Missing value for --target.'
            [ "$TARGET_SET" -eq 0 ] || die 'Duplicate --target flag.'
            TARGET="$2"
            TARGET_SET=1
            shift 2
            ;;
        --target=*)
            [ "$TARGET_SET" -eq 0 ] || die 'Duplicate --target flag.'
            TARGET="${1#--target=}"
            TARGET_SET=1
            shift
            ;;
        --preset)
            [ "$#" -ge 2 ] || die 'Missing value for --preset.'
            [ "$PRESET_SET" -eq 0 ] || die 'Duplicate --preset flag.'
            PRESET="$2"
            PRESET_SET=1
            shift 2
            ;;
        --preset=*)
            [ "$PRESET_SET" -eq 0 ] || die 'Duplicate --preset flag.'
            PRESET="${1#--preset=}"
            PRESET_SET=1
            shift
            ;;
        --apply)
            APPLY=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1"
            ;;
    esac
done

if [ "$TARGET_SET" -eq 1 ] && [ "$PRESET_SET" -eq 1 ]; then
    die 'Pass either --target or --preset, not both.'
fi
if [ "$TARGET_SET" -eq 0 ] && [ "$PRESET_SET" -eq 0 ]; then
    die 'Missing destination: pass either --target <dir> or --preset <project-agents|user-agents|codex|dsh>.'
fi

if [ "$TARGET_SET" -eq 1 ]; then
    [ -n "$TARGET" ] || die 'Empty value for --target.'
else
    case "$PRESET" in
        project-agents)
            TARGET="./.agents/skills"
            ;;
        user-agents)
            [ -n "${HOME:-}" ] || die 'HOME is not set for preset user-agents.'
            TARGET="${HOME}/.agents/skills"
            ;;
        codex)
            [ -n "${HOME:-}" ] || die 'HOME is not set for preset codex.'
            TARGET="${HOME}/.codex/skills"
            ;;
        dsh)
            [ -n "${HOME:-}" ] || die 'HOME is not set for preset dsh.'
            TARGET="${HOME}/.dsh/skills"
            ;;
        *)
            die "Invalid --preset '$PRESET'. Expected one of: project-agents, user-agents, codex, dsh."
            ;;
    esac
fi

case "/$TARGET/" in
    */.system/*)
        die "Refusing target path referencing '.system': $TARGET"
        ;;
esac

if [ -L "$TARGET" ]; then
    die "Refusing symlinked target root: $TARGET"
fi
if [ -e "$TARGET" ] && [ ! -d "$TARGET" ]; then
    die "Target path exists as a non-directory: $TARGET"
fi

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SKILLS_ROOT="$SCRIPT_DIR/skills"
[ -d "$SKILLS_ROOT" ] || die "Pack skills directory not found: $SKILLS_ROOT"

detect_hash_tool

INSTALL_COUNT=0
UPDATE_COUNT=0
UNCHANGED_COUNT=0
PLAN_LINES=''

for skill in $CANONICAL_SKILLS; do
    src_skill="$SKILLS_ROOT/$skill"
    [ -f "$src_skill/SKILL.md" ] || die "Missing canonical skill file: $src_skill/SKILL.md"
    assert_no_symlinks_in_dir "$src_skill"

    dst_skill="$TARGET/$skill"
    assert_no_symlinks_in_dir "$dst_skill"

    src_manifest=$(dir_manifest "$src_skill")
    if [ ! -e "$dst_skill" ]; then
        action='install'
        INSTALL_COUNT=$((INSTALL_COUNT + 1))
    else
        dst_manifest=$(dir_manifest "$dst_skill")
        if [ "$src_manifest" = "$dst_manifest" ]; then
            action='unchanged'
            UNCHANGED_COUNT=$((UNCHANGED_COUNT + 1))
        else
            action='update'
            UPDATE_COUNT=$((UPDATE_COUNT + 1))
        fi
    fi

    if [ -z "$PLAN_LINES" ]; then
        PLAN_LINES="${action}:${skill}"
    else
        PLAN_LINES="${PLAN_LINES} ${action}:${skill}"
    fi
done

if [ "$APPLY" -eq 1 ]; then
    MODE_LABEL='Apply'
else
    MODE_LABEL='DryRun'
fi

printf 'Mode: %s | Target: %s\n' "$MODE_LABEL" "$TARGET"
for entry in $PLAN_LINES; do
    act="${entry%%:*}"
    sk="${entry#*:}"
    printf '  %-9s %s\n' "$act" "$sk"
done

if [ "$APPLY" -eq 0 ]; then
    printf 'Summary (DryRun): install=%s update=%s unchanged=%s\n' "$INSTALL_COUNT" "$UPDATE_COUNT" "$UNCHANGED_COUNT"
    printf 'DryRun complete: no changes written. Re-run with --apply to install or update.\n'
    exit 0
fi

mkdir -p "$TARGET"

for entry in $PLAN_LINES; do
    act="${entry%%:*}"
    sk="${entry#*:}"
    if [ "$act" = 'unchanged' ]; then
        continue
    fi

    src_skill="$SKILLS_ROOT/$sk"
    dst_skill="$TARGET/$sk"
    stage_dir="$TARGET/.tmp-${sk}.$$"
    backup_dir="$TARGET/.bak-${sk}.$$"

    rm -rf "$stage_dir" "$backup_dir"
    mkdir -p "$stage_dir"
    (cd "$src_skill" && cp -R . "$stage_dir")

    src_manifest=$(dir_manifest "$src_skill")
    stage_manifest=$(dir_manifest "$stage_dir")
    if [ "$src_manifest" != "$stage_manifest" ]; then
        rm -rf "$stage_dir"
        die "Staging verification failed for skill '$sk'."
    fi

    had_backup=0
    if [ -d "$dst_skill" ]; then
        mv "$dst_skill" "$backup_dir"
        had_backup=1
    fi

    if ! mv "$stage_dir" "$dst_skill"; then
        rm -rf "$stage_dir"
        if [ "$had_backup" -eq 1 ] && [ -d "$backup_dir" ] && [ ! -e "$dst_skill" ]; then
            mv "$backup_dir" "$dst_skill" || true
        fi
        die "Failed to move staged skill into place: $dst_skill"
    fi

    if [ "$had_backup" -eq 1 ] && [ -d "$backup_dir" ]; then
        rm -rf "$backup_dir"
    fi
done

printf 'Summary (Apply): install=%s update=%s unchanged=%s\n' "$INSTALL_COUNT" "$UPDATE_COUNT" "$UNCHANGED_COUNT"
