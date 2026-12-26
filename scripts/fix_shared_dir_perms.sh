#!/usr/bin/env bash
# fix_shared_dir_perms.sh
# Repairs group ownership, mode 2770 bits, and ACLs on a shared
# directory while skipping mountpoints and excluded subtrees.

set -Eeuo pipefail

DEFAULT_SHARED_DIR="/z"
DEFAULT_GROUP="wheel"
SHARED_DIR="${1:-$DEFAULT_SHARED_DIR}"
GROUP="${2:-$DEFAULT_GROUP}"

if [[ $SHARED_DIR != / ]]; then
  SHARED_DIR="${SHARED_DIR%/}"
fi

[[ -d $SHARED_DIR ]] || exit 0

if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$SHARED_DIR" 2>/dev/null; then
  exit 0
fi

base_name="$(basename "$SHARED_DIR")"
declare -a prune_expr=( -name '.git' -o -name '.Trash' -o -name '.Trash-*' )

case $base_name in
  z)
    prune_expr+=( -o -name '.atlas' )
    ;;
  z-drive)
    prune_expr+=( -o -name '.atlas' -o -path "$SHARED_DIR/cloud" -o -path "$SHARED_DIR/.sync-state" )
    ;;
esac

if command -v mountpoint >/dev/null 2>&1; then
  while IFS= read -r -d '' child; do
    if mountpoint -q "$child" 2>/dev/null; then
      prune_expr+=( -o -path "$child" )
    fi
  done < <(find "$SHARED_DIR" -xdev -mindepth 1 \( "${prune_expr[@]}" \) -prune -o -type d -print0 2>/dev/null)
fi

find "$SHARED_DIR" -xdev \( "${prune_expr[@]}" \) -prune -o \
  ! -group "$GROUP" -exec chown :"$GROUP" {} + 2>/dev/null || true
find "$SHARED_DIR" -xdev \( "${prune_expr[@]}" \) -prune -o \
  -type f \( ! -perm -g=rw -o -perm /o=rwx \) -exec chmod g+rwX,o-rwx {} + 2>/dev/null || true
find "$SHARED_DIR" -xdev \( "${prune_expr[@]}" \) -prune -o \
  -type d \( ! -perm -g=rwxs -o -perm /o=rwx \) -exec chmod g+rwxs,o-rwx {} + 2>/dev/null || true
find "$SHARED_DIR" -xdev \( "${prune_expr[@]}" \) -prune -o \
  -exec setfacl -m g:"$GROUP":rwx -m m::rwx {} + 2>/dev/null || true
find "$SHARED_DIR" -xdev \( "${prune_expr[@]}" \) -prune -o \
  -type d -exec setfacl -d -m g:"$GROUP":rwx -m m::rwx {} + 2>/dev/null || true

exit 0
