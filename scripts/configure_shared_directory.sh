#!/usr/bin/env bash

install_fix_script() {
  local fix_script="/usr/local/bin/$FIX_SCRIPT_NAME"
  local source_fix_script="$SCRIPT_DIR/scripts/$FIX_SCRIPT_NAME"

  step '7/9 - Creating permission-fix script...'
  cp "$source_fix_script" "$fix_script"
  chmod +x "$fix_script"
  ok "Fix script created at $fix_script"
}

backup_directory_acls() {
  local shared_dir=$1
  local slug
  local backup_file

  if ! command -v getfacl &>/dev/null || ! getfacl "$shared_dir" &>/dev/null; then
    return 0
  fi

  slug="$(service_name_for_dir "$shared_dir")"
  backup_file="/tmp/shared_dir_acl_backup_${slug}_$(date +%Y%m%d_%H%M%S).txt"
  getfacl "$shared_dir" > "$backup_file" 2>/dev/null || true
  info "ACL backup saved to: $backup_file"
}

directory_has_required_acls() {
  local shared_dir=$1
  local acls

  acls="$(getfacl -p "$shared_dir" 2>/dev/null)" || return 1
  grep -qx "group:${SHARE_GROUP}:rwx" <<<"$acls" &&
    grep -qx 'mask::rwx' <<<"$acls" &&
    grep -qx "default:group:${SHARE_GROUP}:rwx" <<<"$acls" &&
    grep -qx 'default:mask::rwx' <<<"$acls"
}

apply_directory_contract() {
  local shared_dir=$1
  local explicit_owner=${2:-}
  local owner
  local existed=false
  local backed_up=false
  local changed=false
  local current_owner=""
  local current_mode=""
  local source_fix_script="$SCRIPT_DIR/scripts/$FIX_SCRIPT_NAME"

  if is_mountpoint "$shared_dir"; then
    warn "Skipping mountpoint $shared_dir (mountpoints are never modified)."
    return 0
  fi

  step "4/9 - Creating directory $shared_dir..."
  if [[ -d $shared_dir ]]; then
    existed=true
    ok "Directory $shared_dir already exists."
  elif ! mkdir -p "$shared_dir"; then
    error "Could not create directory $shared_dir."
    return 1
  else
    changed=true
    ok "Directory $shared_dir created."
  fi

  owner="$(resolve_directory_owner "$shared_dir" "$explicit_owner")"

  step '5/9 - Configuring owner and base permissions...'
  if [[ $existed == true ]]; then
    current_owner="$(stat -c '%U:%G' "$shared_dir" 2>/dev/null || true)"
  fi
  if [[ $current_owner == "${owner}:${SHARE_GROUP}" ]]; then
    ok "Owner already set to: ${owner}:${SHARE_GROUP}"
  else
    if [[ $existed == true && $backed_up == false ]]; then
      backup_directory_acls "$shared_dir"
      backed_up=true
    fi
    if ! chown "${owner}:${SHARE_GROUP}" "$shared_dir"; then
      error "Could not change owner of $shared_dir."
      return 1
    fi
    changed=true
    ok "Owner set to: ${owner}:${SHARE_GROUP}"
  fi

  if [[ $existed == true ]]; then
    current_mode="$(stat -c '%a' "$shared_dir" 2>/dev/null || true)"
  fi
  if [[ $current_mode == "2770" ]]; then
    ok 'Base permissions already set: 2770 (SGID + rwx owner/group, no sticky bit)'
  else
    if [[ $existed == true && $backed_up == false ]]; then
      backup_directory_acls "$shared_dir"
      backed_up=true
    fi
    if ! chmod 2770 "$shared_dir"; then
      error "Could not set permissions on $shared_dir."
      return 1
    fi
    changed=true
    ok 'Base permissions set: 2770 (SGID + rwx owner/group, no sticky bit)'
  fi

  step "6/9 - Applying ACLs for full access for group $SHARE_GROUP..."
  if [[ $existed == true ]] && directory_has_required_acls "$shared_dir"; then
    ok 'ACLs already configured.'
  else
    if [[ $existed == true && $backed_up == false ]]; then
      backup_directory_acls "$shared_dir"
    fi
    setfacl -b "$shared_dir" 2>/dev/null || true
    if ! setfacl -m g:"$SHARE_GROUP":rwx -m m::rwx "$shared_dir" 2>/dev/null; then
      warn 'No existing files to apply ACLs to, or there was a minor error.'
    fi
    if ! setfacl -d -m g:"$SHARE_GROUP":rwx -m m::rwx "$shared_dir"; then
      error 'Could not apply default ACLs.'
      return 1
    fi
    changed=true
    ok 'ACLs applied successfully.'
  fi

  if [[ $changed == true ]]; then
    if [[ $(basename "$shared_dir") != .sync-state ]]; then
      "$source_fix_script" "$shared_dir" "$SHARE_GROUP"
    fi
    ok 'Permissions fixed on initial run.'
  else
    ok 'Directory already converged; no changes applied.'
  fi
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

clone_if_missing() {
  local dest=$1
  local url=$2
  local branch=${3:-}
  local tmp
  local -a clone_cmd=(git clone)

  if [[ -d $dest/.git ]]; then
    info "Clone already present at $dest; leaving it in place."
    return 0
  fi

  if [[ -n $branch ]]; then
    clone_cmd+=(-b "$branch")
  fi
  clone_cmd+=("$url")

  mkdir -p "$(dirname "$dest")"
  if [[ -d $dest ]] && [[ -n $(find "$dest" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/shared_dir-clone.XXXXXX")"
    "${clone_cmd[@]}" "$tmp/src"
    mkdir -p "$dest"
    cp -a "$tmp/src/.git" "$dest/.git"
    tar -C "$tmp/src" --exclude .git -cf - . | tar -C "$dest" --skip-old-files -xf -
    rm -rf "$tmp"
  else
    "${clone_cmd[@]}" "$dest"
  fi
}

configure_slice_clones() {
  local prefix=$1
  local nvims="${prefix}/z/nvims"
  local nyxuri="${prefix}/z/nyxuri"
  local craft="${nvims}/dotfiles-craftzdog"

  clone_if_missing "${prefix}/z/rf-dotfiles" \
    'https://github.com/robert-flo/rf-dotfiles.git'
  clone_if_missing "${prefix}/z/wallpaper-collection" \
    'https://github.com/robert-flo/wallpaper-collection.git'
  clone_if_missing "${prefix}/z/pj-omarchy" \
    'https://github.com/robert-flo/pj-omarchy.git'
  clone_if_missing "$nyxuri" \
    'https://github.com/robert-flo/PJ-NIRI-fo-nyxuri.git' personal
  git -C "$nyxuri" remote add upstream 'https://github.com/ech678/Nyxuri.git' 2>/dev/null || true
  clone_if_missing "${prefix}/z/nyxuri-upstream" \
    'https://github.com/ech678/Nyxuri.git'
  clone_if_missing "${nvims}/rvim" \
    'https://github.com/robert-flo/rvim.git'
  clone_if_missing "$craft" \
    'https://github.com/robert-flo/dotfiles-craftzdog.git' personal
  git -C "$craft" remote add upstream 'https://github.com/craftzdog/dotfiles.git' 2>/dev/null || true
  git -C "$craft" remote set-url --push upstream DISABLE 2>/dev/null || true
  clone_if_missing "${nvims}/nvim2k" \
    'https://github.com/2KAbhishek/nvim2k.git'
}

link_slice_home() {
  local home=$1
  local prefix=$2
  local owner_spec=${3:-}
  local zdrive="${prefix}/z-drive"
  local wall="${prefix}/z/wallpaper-collection"
  local rel
  local -a home_paths=(
    _boveda
    Cloud
    Idalia
    Uploads-Gracie
    Vaughan
    Work
    Work/tries
    Android
    Android/Sdk
    .local
    .local/share
    .local/share/clavis
    .local/share/clavis/wallpapers
    .local/share/clavis/wallpapers/video
    Pictures
    Pictures/Wallpapers
    Pictures/Wallpapers/collection
    Pictures/Wallpapers/video
    .config
    .config/noctalia
    .config/noctalia/wallpapers
  )

  ensure_symlink "${zdrive}/boveda" "${home}/_boveda"
  ensure_symlink "${zdrive}/cloud" "${home}/Cloud"
  ensure_symlink "${zdrive}/idalia" "${home}/Idalia"
  ensure_symlink "${zdrive}/uploads-gracie" "${home}/Uploads-Gracie"
  ensure_symlink "${zdrive}/vaughan" "${home}/Vaughan"
  mkdir -p "${home}/Work"
  ensure_symlink "${zdrive}/tries" "${home}/Work/tries"
  mkdir -p "${home}/Android"
  ensure_symlink "${prefix}/opt/android-sdk" "${home}/Android/Sdk"
  mkdir -p "${home}/.local/share/clavis/wallpapers"
  ensure_symlink "${wall}/video" "${home}/.local/share/clavis/wallpapers/video"
  mkdir -p "${home}/Pictures/Wallpapers"
  ensure_symlink "$wall" "${home}/Pictures/Wallpapers/collection"
  ensure_symlink "${wall}/video" "${home}/Pictures/Wallpapers/video"
  mkdir -p "${home}/.config/noctalia"
  ensure_symlink "$wall" "${home}/.config/noctalia/wallpapers"

  if [[ -n $owner_spec ]]; then
    for rel in "${home_paths[@]}"; do
      if [[ -e "${home}/${rel}" || -L "${home}/${rel}" ]]; then
        chown -h "$owner_spec" "${home}/${rel}" 2>/dev/null || true
      fi
    done
  fi
}

configure_slice_links() {
  local prefix=$1
  local nvims="${prefix}/z/nvims"
  local craft="${nvims}/dotfiles-craftzdog"
  local cvim_target="${craft}/dot_config/nvim"
  local group_line
  local members
  local user
  local passwd_entry
  local home_dir
  local uid
  local gid
  local -a users=()

  if [[ -d ${craft}/.config/nvim ]]; then
    cvim_target="${craft}/.config/nvim"
  fi

  ensure_symlink "${prefix}/z/pj-omarchy/fo-omarchy" "${prefix}/z/fo-omarchy"
  ensure_symlink "${prefix}/z/pj-omarchy/rf-fork-docs" "${prefix}/z/fork-docs"
  ensure_symlink "${nvims}/rvim" "${nvims}/nvim"
  ensure_symlink "${nvims}/nvim2k" "${nvims}/2kvim"
  ensure_symlink "$cvim_target" "${nvims}/cvim"

  mkdir -p "${prefix}/etc/skel"
  link_slice_home "${prefix}/etc/skel" "$prefix" ""

  group_line="$(getent group "$SHARE_GROUP" || true)"
  members="${group_line##*:}"
  IFS=',' read -r -a users <<< "$members"
  for user in "${users[@]}"; do
    [[ -n $user && $user != root ]] || continue
    passwd_entry="$(getent passwd "$user" || true)"
    [[ -n $passwd_entry ]] || continue
    uid="$(cut -d: -f3 <<<"$passwd_entry")"
    gid="$(cut -d: -f4 <<<"$passwd_entry")"
    home_dir="$(cut -d: -f6 <<<"$passwd_entry")"
    [[ $uid != 0 && -n $home_dir && $home_dir != / ]] || continue
    # Keep host /home paths inside the --root sandbox. Fixture homes already
    # live under the test tree and stay as getent reported them.
    if [[ -n $prefix ]]; then
      case $home_dir in
        "$prefix"|"$prefix"/*) ;;
        /home/*|/root)
          home_dir="${prefix}${home_dir}"
          ;;
      esac
    fi
    mkdir -p "$home_dir"
    link_slice_home "$home_dir" "$prefix" "${uid}:${gid}"
  done
}

install_slice_wrappers() {
  local prefix=${1:-}
  local wrapper
  local src="$SCRIPT_DIR/assets/nvim-wrappers"
  local bin_dir="${prefix}/usr/local/bin"

  mkdir -p "$bin_dir"
  for wrapper in nvim rvim cvim 2kvim craftvim; do
    cp "$src/$wrapper" "${bin_dir}/${wrapper}"
    chmod +x "${bin_dir}/${wrapper}"
  done
}

install_android_environment() {
  local prefix=${1:-}
  local src="$SCRIPT_DIR/assets/android"

  mkdir -p "${prefix}/etc/environment.d" "${prefix}/etc/profile.d" "${prefix}/etc/fish/conf.d"
  cp "$src/10-android.conf" "${prefix}/etc/environment.d/10-android.conf"
  cp "$src/android.sh" "${prefix}/etc/profile.d/android.sh"
  cp "$src/android.fish" "${prefix}/etc/fish/conf.d/android.fish"
}

configure_slice_safe_directories() {
  local prefix=$1
  local path
  local -a paths=(
    /z '/z/*'
    /z-drive '/z-drive/*'
    /zt '/zt/*'
    /z-home-repos '/z-home-repos/*'
    /opt/android-sdk '/opt/android-sdk/*'
    /z/android-projects '/z/android-projects/*'
    /opt/src '/opt/src/*'
    /z/pj-omarchy '/z/pj-omarchy/*'
    /z/nvims '/z/nvims/*'
  )

  for path in "${paths[@]}"; do
    add_git_safe_directory "${prefix}${path}"
  done
}

install_xdg_trash() {
  local dir=$1

  mkdir -p "$dir/.Trash"
  chmod 3770 "$dir/.Trash"
  setfacl -m g:"$SHARE_GROUP":rwx -m m::rwx "$dir/.Trash" 2>/dev/null || true
  setfacl -d -m g:"$SHARE_GROUP":rwx -m m::rwx "$dir/.Trash" 2>/dev/null || true
}

install_xdg_mount_trash_for_user() {
  local mount_root=$1
  local uid=$2
  local gid=$3
  local trash_dir

  if [[ $mount_root == / ]]; then
    trash_dir="/.Trash-${uid}"
  else
    trash_dir="${mount_root%/}/.Trash-${uid}"
  fi

  mkdir -p "$trash_dir/files" "$trash_dir/info"
  chmod 0700 "$trash_dir" "$trash_dir/files" "$trash_dir/info"
  chown "${uid}:${gid}" "$trash_dir" "$trash_dir/files" "$trash_dir/info" 2>/dev/null || true
}

configure_slice_trash() {
  local prefix=$1
  local rel_dir
  local mount_root
  local seen_root
  local already_seen
  local group_line
  local members
  local user
  local passwd_entry
  local uid
  local gid
  local -a users=()
  local -a mount_roots=()
  local -a trash_roots=(
    /z
    /z-drive
    /zt
    /z-home-repos
    /opt/android-sdk
    /z/android-projects
  )

  for rel_dir in "${trash_roots[@]}"; do
    install_xdg_trash "${prefix}${rel_dir}"
  done

  # Freedesktop XDG Trash resolves $topdir/.Trash-$uid on the mountpoint root
  # of the filesystem holding /z* (usually / when /z is not a separate mount).
  if [[ -n $prefix ]]; then
    mount_roots=("$prefix")
  else
    for rel_dir in "${trash_roots[@]}"; do
      [[ -d $rel_dir ]] || continue
      mount_root="$(stat -c '%m' "$rel_dir" 2>/dev/null || printf '/')"
      already_seen=false
      for seen_root in "${mount_roots[@]}"; do
        if [[ $seen_root == "$mount_root" ]]; then
          already_seen=true
          break
        fi
      done
      if [[ $already_seen == false ]]; then
        mount_roots+=("$mount_root")
      fi
    done
  fi

  group_line="$(getent group "$SHARE_GROUP" || true)"
  members="${group_line##*:}"
  IFS=',' read -r -a users <<< "$members"
  for user in "${users[@]}"; do
    [[ -n $user && $user != root ]] || continue
    passwd_entry="$(getent passwd "$user" || true)"
    [[ -n $passwd_entry ]] || continue
    uid="$(cut -d: -f3 <<<"$passwd_entry")"
    gid="$(cut -d: -f4 <<<"$passwd_entry")"
    [[ -n $uid && $uid != 0 && -n $gid ]] || continue
    for mount_root in "${mount_roots[@]}"; do
      install_xdg_mount_trash_for_user "$mount_root" "$uid" "$gid"
    done
  done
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

  configure_slice_clones "$prefix"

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
        .git|.atlas|.Trash|cloud|.sync-state|tries|vaughan|idalia|uploads-gracie|boveda)
          continue
          ;;
      esac
      apply_directory_contract "$child_dir"
    done < <(find "${prefix}/z-drive" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
  fi

  configure_slice_links "$prefix"
  install_slice_wrappers "$prefix"
  install_android_environment "$prefix"
  configure_slice_safe_directories "$prefix"
  configure_slice_trash "$prefix"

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
