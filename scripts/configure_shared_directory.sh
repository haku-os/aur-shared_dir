#!/usr/bin/env bash

install_fix_script() {
  local fix_script="/usr/local/bin/$FIX_SCRIPT_NAME"
  local source_fix_script="$SCRIPT_DIR/scripts/$FIX_SCRIPT_NAME"

  step '7/9 - Creating permission-fix script...'
  cp "$source_fix_script" "$fix_script"
  chmod +x "$fix_script"
  ok "Fix script created at $fix_script"
}

apply_directory_contract() {
  local shared_dir=$1
  local explicit_owner=${2:-}
  local owner
  local backup_file
  local slug
  local source_fix_script="$SCRIPT_DIR/scripts/$FIX_SCRIPT_NAME"

  if is_mountpoint "$shared_dir"; then
    warn "Skipping mountpoint $shared_dir (mountpoints are never modified)."
    return 0
  fi

  step "4/9 - Creating directory $shared_dir..."
  if [[ -d $shared_dir ]]; then
    warn "Directory $shared_dir already exists."
    warn 'Existing files will be preserved and permissions will be updated.'

    if getfacl "$shared_dir" &>/dev/null; then
      slug="$(service_name_for_dir "$shared_dir")"
      backup_file="/tmp/shared_dir_acl_backup_${slug}_$(date +%Y%m%d_%H%M%S).txt"
      getfacl "$shared_dir" > "$backup_file" 2>/dev/null || true
      info "ACL backup saved to: $backup_file"
    fi
  elif ! mkdir -p "$shared_dir"; then
    error "Could not create directory $shared_dir."
    return 1
  else
    ok "Directory $shared_dir created."
  fi

  owner="$(resolve_directory_owner "$shared_dir" "$explicit_owner")"

  step '5/9 - Configuring owner and base permissions...'
  if ! chown "${owner}:${SHARE_GROUP}" "$shared_dir"; then
    error "Could not change owner of $shared_dir."
    return 1
  fi
  ok "Owner set to: ${owner}:${SHARE_GROUP}"

  if ! chmod 2770 "$shared_dir"; then
    error "Could not set permissions on $shared_dir."
    return 1
  fi
  ok 'Base permissions set: 2770 (SGID + rwx owner/group, no sticky bit)'

  step "6/9 - Applying ACLs for full access for group $SHARE_GROUP..."
  setfacl -b "$shared_dir" 2>/dev/null || true
  if ! setfacl -m g:"$SHARE_GROUP":rwx -m m::rwx "$shared_dir" 2>/dev/null; then
    warn 'No existing files to apply ACLs to, or there was a minor error.'
  fi
  if ! setfacl -d -m g:"$SHARE_GROUP":rwx -m m::rwx "$shared_dir"; then
    error 'Could not apply default ACLs.'
    return 1
  fi
  ok 'ACLs applied successfully.'

  if [[ $(basename "$shared_dir") != .sync-state ]]; then
    "$source_fix_script" "$shared_dir" "$SHARE_GROUP"
  fi
  ok 'Permissions fixed on initial run.'
}

install_directory_monitoring() {
  local shared_dir=$1
  local enable_units=${2:-true}
  local service_name
  local fix_script
  local watcher_script
  local service_file
  local timer_file
  local exclude_regex

  service_name="$(service_name_for_dir "$shared_dir")"
  fix_script="/usr/local/bin/$FIX_SCRIPT_NAME"
  watcher_script="/usr/local/bin/${service_name}_watcher.sh"
  service_file="/etc/systemd/system/${service_name}.service"
  timer_file="/etc/systemd/system/${service_name}.timer"
  exclude_regex="$(watcher_exclude_regex "$shared_dir")"

  install_fix_script

  step '8/9 - Creating real-time monitoring systemd service...'
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n\n' "# ${service_name}_watcher.sh"
    printf '%s\n\n' 'set -Eeuo pipefail'
    printf '%s\n' "SHARED_DIR=\"$shared_dir\""
    printf '%s\n' "FIX_SCRIPT=\"$fix_script\""
    printf '%s\n\n' "GROUP=\"$SHARE_GROUP\""
    printf '%s\n' '"$FIX_SCRIPT" "$SHARED_DIR" "$GROUP"'
    printf '%s\n' 'while true; do'
    printf '%s\n' "  inotifywait -r -e create,modify,move,attrib --exclude \"$exclude_regex\" \"\$SHARED_DIR\" 2>/dev/null || true"
    printf '%s\n' '  sleep 0.1'
    printf '%s\n' '  "$FIX_SCRIPT" "$SHARED_DIR" "$GROUP"'
    printf '%s\n' 'done'
  } > "$watcher_script"
  chmod +x "$watcher_script"
  ok "Watcher script created at $watcher_script"

  {
    printf '%s\n' '[Unit]'
    printf '%s\n' "Description=Monitors $shared_dir and fixes permissions in real time"
    printf '%s\n\n' 'After=local-fs.target'
    printf '%s\n' '[Service]'
    printf '%s\n' 'Type=simple'
    printf '%s\n' "ExecStart=$watcher_script"
    printf '%s\n' 'Restart=always'
    printf '%s\n\n' 'RestartSec=5'
    printf '%s\n' '[Install]'
    printf '%s\n' 'WantedBy=multi-user.target'
  } > "$service_file"
  ok "Systemd service created: ${service_name}.service"

  {
    printf '%s\n' '[Unit]'
    printf '%s\n\n' "Description=Fixes permissions on $shared_dir every 30 seconds (backup)"
    printf '%s\n' '[Timer]'
    printf '%s\n' 'OnBootSec=10'
    printf '%s\n' 'OnUnitActiveSec=30s'
    printf '%s\n\n' 'AccuracySec=1s'
    printf '%s\n' '[Install]'
    printf '%s\n' 'WantedBy=timers.target'
  } > "$timer_file"
  ok "Systemd timer created: ${service_name}.timer"

  if [[ $enable_units == true ]]; then
    systemctl daemon-reload
    systemctl stop "${service_name}.service" 2>/dev/null || true
    systemctl stop "${service_name}.timer" 2>/dev/null || true
    if ! systemctl enable --now "${service_name}.service"; then
      error "Could not start service ${service_name}.service"
      error "Check the logs with: journalctl -u ${service_name}.service"
      return 1
    fi
    ok "Service ${service_name}.service enabled and started."
    if ! systemctl enable --now "${service_name}.timer"; then
      warn "Could not start timer ${service_name}.timer"
      warn 'The main service should be sufficient.'
    else
      ok "Timer ${service_name}.timer enabled and started."
    fi
  fi
}

configure_shared_directory() {
  local shared_dir=$1
  local with_monitoring=${2:-true}
  local enable_units=${3:-true}
  local explicit_owner=${4:-}
  local service_name

  if is_mountpoint "$shared_dir"; then
    warn "Skipping mountpoint $shared_dir (mountpoints are never modified)."
    return 0
  fi

  apply_directory_contract "$shared_dir" "$explicit_owner"

  if [[ $with_monitoring != true ]]; then
    ok 'Configuration completed successfully.'
    return 0
  fi

  service_name="$(service_name_for_dir "$shared_dir")"

  install_directory_monitoring "$shared_dir" "$enable_units"

  step '9/9 - Verifying final configuration...'
  printf '\n========================================\n'
  printf '%s\n' '       CONFIGURATION VERIFICATION'
  printf '%s\n' '========================================'
  if [[ $enable_units == true ]]; then
    printf '\n--- Service status ---\n'
    systemctl status "${service_name}.service" --no-pager -l || true
    printf '\n--- Timer status ---\n'
    systemctl status "${service_name}.timer" --no-pager -l || true
  fi
  printf '\n--- Directory permissions ---\n'
  ls -ld "$shared_dir"
  printf '\n--- Directory ACLs ---\n'
  getfacl "$shared_dir"
  printf '\n--- Current members of group %s ---\n' "$SHARE_GROUP"
  getent group "$SHARE_GROUP"
  printf '\n========================================\n'
  printf '%s\n' '              FINAL SUMMARY'
  printf '%s\n' '========================================'
  printf '\n  Directory:            %s\n' "$shared_dir"
  printf '  Group:                %s\n' "$SHARE_GROUP"
  printf '%s\n' '  Base permissions:     2770 (SGID, no sticky bit)'
  printf '%s\n' '  Group access:         Read, write, execute FULL'
  printf '%s\n\n' '  Other access:         NONE'
  printf '%s\n' '  Active monitoring:'
  printf '    - inotify (real-time):  %s.service\n' "$service_name"
  printf '    - Timer (every 30s):    %s.timer\n' "$service_name"
  printf '\n%s\n' "  Any member of '$SHARE_GROUP' can:"
  printf '%s\n' '      - Create files and folders'
  printf '%s\n' '      - Read other group members'\'' files'
  printf '%s\n' '      - Modify other group members'\'' files'
  printf '%s\n' '      - Delete other group members'\'' files'
  printf '%s\n\n' '      - Execute other group members'\'' scripts'
  printf '%s\n' '  New files automatically inherit:'
  printf '      - Group: %s\n' "$SHARE_GROUP"
  printf '%s\n' '      - Permissions: g+rwx (fixed in real time)'
  printf '%s\n' '========================================'
  printf '\nTo add users to group %s:\n' "$SHARE_GROUP"
  printf '  sudo usermod -aG %s <username>\n' "$SHARE_GROUP"
  printf '%s\n' 'The added user'\''s current group membership is cached until they'
  printf '%s\n' 'start a new session. Either option works:'
  printf '%s\n' '  - Log out and log back in, or'
  printf '%s\n' "  - Run 'newgrp $SHARE_GROUP' in their current terminal (only affects"
  printf '%s\n' '    that terminal, not the whole desktop session).'
  printf '\n%s\n' 'Useful commands:'
  printf '  sudo systemctl status %s.service   # Check status\n' "$service_name"
  printf '  sudo systemctl restart %s.service  # Restart\n' "$service_name"
  printf '  sudo journalctl -u %s.service -f   # View logs\n\n' "$service_name"
  ok 'Configuration completed successfully.'
}

configure_slice() {
  local root_prefix=${1:-/}
  local with_monitoring=${2:-true}
  local opt_src_owner=${3:-}
  local prefix=""
  local rel_dir
  local target_dir
  local child_dir
  local child_name

  if [[ $root_prefix != / ]]; then
    prefix="${root_prefix%/}"
  fi

  local -a slice_directories=(
    # 14 Capa 02 routes
    /z
    /z/nvims
    /z/wallpaper-collection
    /z/android-projects
    /z-home-repos
    /zt
    /z-drive
    /z-drive/tries
    /z-drive/vaughan
    /z-drive/idalia
    /z-drive/uploads-gracie
    /z-drive/boveda
    /z-drive/cloud
    /opt/android-sdk
    # 17 additional slice directories
    /z/pixel-art
    /z/kaku-board
    /z/kaku-board-sync
    /z/vaults
    /z/appimages
    /z/sincronizacion-backup
    /z/haku-subq-setup
    /z/repos
    /z/bare
    /z/PJ-NIRI-rf-omarchy-workstation
    /z/wallpaper-collection/favorites
    /z-home-repos/.bare
    /z-home-repos/repos
    /zt/.tmp
    /zt/subq-setup
    /zt/yt-downloads
    /opt/src
  )

  for rel_dir in "${slice_directories[@]}"; do
    target_dir="${prefix}${rel_dir}"
    if [[ $rel_dir == /opt/src ]]; then
      apply_directory_contract "$target_dir" "$opt_src_owner"
    else
      apply_directory_contract "$target_dir"
    fi
  done

  # Apply contract to existing third-party directories without creating them.
  local -a existing_only_directories=(
    /z/pj-omarchy
    /z/wallpaper-collection/video_originals
    /z-drive/.sync-state
  )

  for rel_dir in "${existing_only_directories[@]}"; do
    target_dir="${prefix}${rel_dir}"
    if [[ -d $target_dir ]]; then
      apply_directory_contract "$target_dir"
    fi
  done

  # Apply contract to any existing synchub pull/replica directories under /z-drive.
  if [[ -d "${prefix}/z-drive" ]]; then
    while IFS= read -r -d '' child_dir; do
      child_name="$(basename "$child_dir")"
      case $child_name in
        .git|.atlas|cloud|.sync-state|tries|vaughan|idalia|uploads-gracie|boveda)
          continue
          ;;
      esac
      apply_directory_contract "$child_dir"
    done < <(find "${prefix}/z-drive" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
  fi

  if [[ $with_monitoring == true ]]; then
    local -a monitored_units=(
      z-perms
      z-drive-perms
      z-home-repos-perms
      zt-perms
      android-projects-perms
      android-sdk-perms
    )
    local unit_name

    install_fix_script
    for unit_name in "${monitored_units[@]}"; do
      cp "$SCRIPT_DIR/scripts/${unit_name}_watcher.sh" "/usr/local/bin/${unit_name}_watcher.sh"
      chmod +x "/usr/local/bin/${unit_name}_watcher.sh"
      cp "$SCRIPT_DIR/systemd/${unit_name}.service" "/etc/systemd/system/${unit_name}.service"
      cp "$SCRIPT_DIR/systemd/${unit_name}.timer" "/etc/systemd/system/${unit_name}.timer"
    done
  fi

  ok 'Slice configuration completed successfully.'
}
