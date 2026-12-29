#!/usr/bin/env bash

set -Eeuo pipefail

# This suite must never run as root: the non-root refusal case would stop
# being a refusal test and could mutate the real /z of the host.
if ((EUID == 0)); then
  printf 'FAIL: run this suite as a non-root user (as root it could touch the real /z)\n' >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHARED_DIR_SRC="$ROOT_DIR/shared_dir"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/shared_dir-test.XXXXXX")"

trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

require_output() {
  grep -Fq "$2" "$1" || fail "missing output in ${1##*/}: $2"
}

require_file() {
  [[ -f $1 ]] || fail "missing file: $1"
}

require_symlink() {
  local link=$1
  local want=$2
  local got

  [[ -L $link ]] || fail "missing symlink: $link"
  got="$(readlink "$link")"
  [[ $got == "$want" ]] || fail "symlink $link -> $got (want $want)"
}

# Fixture copy of the installer and its modules plus PATH stubs for privileged
# side effects. The product files on disk are never modified.
build_fixture() {
  local fixture=$1
  local log=$2

  mkdir -p \
    "$fixture/bin" \
    "$fixture/usr/local/bin" \
    "$fixture/etc/systemd/system" \
    "$fixture/tmp" \
    "$fixture/var" \
    "$fixture/home/testuser"

  cp "$SHARED_DIR_SRC" "$fixture/shared_dir"
  cp -R "$ROOT_DIR/helper" "$fixture/helper"
  cp -R "$ROOT_DIR/scripts" "$fixture/scripts"
  [[ -d "$ROOT_DIR/systemd" ]] && cp -R "$ROOT_DIR/systemd" "$fixture/systemd"
  [[ -d "$ROOT_DIR/assets" ]] && cp -R "$ROOT_DIR/assets" "$fixture/assets"
  # Host smoke tests are not root. Open the EUID guard and redirect only the
  # absolute install destinations the product writes, without rewriting paths
  # that already point inside the fixture.
  python3 - "$fixture/shared_dir" "$fixture" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
fixture = sys.argv[2]
replacements = {
    'if [[ $EUID -ne 0 ]]; then': 'if [[ 1 -eq 0 ]]; then',
    'DEFAULT_DIR="/z"': f'DEFAULT_DIR="{fixture}/var/default"',
    '"/usr/local/bin/': f'"{fixture}/usr/local/bin/',
    '"/etc/systemd/system/': f'"{fixture}/etc/systemd/system/',
    '"/etc/skel': f'"{fixture}/etc/skel',
    '"/etc/environment.d': f'"{fixture}/etc/environment.d',
    '"/etc/profile.d': f'"{fixture}/etc/profile.d',
    '"/etc/fish/conf.d': f'"{fixture}/etc/fish/conf.d',
    '"/tmp/shared_dir_acl_backup_': f'"{fixture}/tmp/shared_dir_acl_backup_',
}
default_redirected = False
for candidate in [path, *sorted((path.parent / 'helper').glob('*.sh')), *sorted((path.parent / 'scripts').glob('*.sh'))]:
    text = candidate.read_text()
    if 'DEFAULT_DIR="/z"' in text:
        default_redirected = True
    for old, new in replacements.items():
        text = text.replace(old, new)
    candidate.write_text(text)
# Never let a smoke test fall through to the real default directory.
if not default_redirected:
    sys.exit('fixture did not redirect DEFAULT_DIR="/z"')
PY

  cat > "$fixture/bin/getent" <<EOF
#!/usr/bin/env bash
if [[ \${1:-} == group && \${2:-} == wheel ]]; then
  printf 'wheel:x:10:root,testuser\\n'
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == testuser ]]; then
  printf 'testuser:x:1000:1000:Test:%s:/bin/bash\\n' "$fixture/home/testuser"
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == root ]]; then
  printf 'root:x:0:0:root:%s:/bin/bash\\n' "$fixture/root"
  exit 0
fi
exit 2
EOF

  cat > "$fixture/bin/git" <<EOF
#!/usr/bin/env bash
printf 'git %s\\n' "\$*" >> "$log"
system_cfg="$fixture/var/git-system-config"

if [[ \${1:-} == -C ]]; then
  shift 2
fi

if [[ \${1:-} == clone ]]; then
  dest="\${*: -1}"
  url=""
  for arg in "\$@"; do
    case \$arg in
      https://*|git@*|ssh://*) url=\$arg ;;
    esac
  done
  mkdir -p "\$dest/.git"
  printf '%s\\n' "\$url" > "\$dest/.git/remote-url"
  exit 0
fi

if [[ \${1:-} == config ]]; then
  shift
  key=""
  value=""
  get_all=0
  add=0
  while ((\$#)); do
    case \$1 in
      --system|--global|--local) ;;
      --get-all) get_all=1 ;;
      --add) add=1 ;;
      --*) ;;
      *)
        if [[ -z \$key ]]; then
          key=\$1
        else
          value=\$1
        fi
        ;;
    esac
    shift
  done
  mkdir -p "\$(dirname "\$system_cfg")"
  touch "\$system_cfg"
  if ((get_all)); then
    awk -F= -v k="\$key" '\$1 == k { print \$2 }' "\$system_cfg"
    exit 0
  fi
  if ((add)) && [[ -n \$key && -n \$value ]]; then
    printf '%s=%s\\n' "\$key" "\$value" >> "\$system_cfg"
  fi
  exit 0
fi

exit 0
EOF

  cat > "$fixture/bin/setfacl" <<EOF
#!/usr/bin/env bash
printf 'setfacl %s\n' "\$*" >> "$log"
exit 0
EOF

  cat > "$fixture/bin/getfacl" <<'EOF'
#!/usr/bin/env bash
printf '# file: %s\n' "${1:-}"
printf 'user::rwx\ngroup::rwx\nother::---\n'
exit 0
EOF

  cat > "$fixture/bin/systemctl" <<EOF
#!/usr/bin/env bash
printf 'systemctl %s\n' "\$*" >> "$log"
exit 0
EOF

  cat > "$fixture/bin/chown" <<EOF
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >> "$log"
exit 0
EOF

  cat > "$fixture/bin/chmod" <<EOF
#!/usr/bin/env bash
printf 'chmod %s\n' "\$*" >> "$log"
/usr/bin/chmod "\$@" 2>/dev/null || true
exit 0
EOF

  cat > "$fixture/bin/inotifywait" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

  # pacman must not run during smoke tests. If the installer reaches it, fail.
  cat > "$fixture/bin/pacman" <<EOF
#!/usr/bin/env bash
printf 'pacman %s\n' "\$*" >> "$log"
exit 1
EOF

  chmod +x "$fixture/bin"/*
}

run_with_path() {
  local fixture=$1
  local out=$2
  shift 2

  env PATH="$fixture/bin:/usr/bin:/bin" \
    bash "$fixture/shared_dir" "$@" > "$out" 2>&1
}

# ── Syntax and executable bit ──────────────────────────────────
bash -n "$SHARED_DIR_SRC" || fail 'shared_dir failed bash -n'
bash -n "$ROOT_DIR"/helper/*.sh "$ROOT_DIR"/scripts/*.sh || \
  fail 'shared_dir modules failed bash -n'
[[ -x $SHARED_DIR_SRC ]] || fail 'shared_dir is not executable'

# ── Help is side-effect free ───────────────────────────────────
help_fixture="$TEST_ROOT/help"
help_log="$TEST_ROOT/help.log"
: > "$help_log"
build_fixture "$help_fixture" "$help_log"
run_with_path "$help_fixture" "$TEST_ROOT/help.out" --help || fail 'help failed'
require_output "$TEST_ROOT/help.out" 'Usage: shared_dir [OPTIONS] [DIRECTORY ...]'
require_output "$TEST_ROOT/help.out" 'sudo ./shared_dir /z /team-share'
require_output "$TEST_ROOT/help.out" 'With no DIRECTORY, the installer configures /z.'
[[ ! -s $help_log ]] || fail 'help triggered privileged commands'
run_with_path "$help_fixture" "$TEST_ROOT/help-short.out" -help || fail '-help failed'
require_output "$TEST_ROOT/help-short.out" 'Usage: shared_dir [OPTIONS] [DIRECTORY ...]'

# ── Non-root must refuse ───────────────────────────────────────
non_root_status=0
"$SHARED_DIR_SRC" "$TEST_ROOT/var/z" > "$TEST_ROOT/non-root.out" 2>&1 || non_root_status=$?
((non_root_status != 0)) || fail 'non-root invocation did not fail'
require_output "$TEST_ROOT/non-root.out" 'This script must be run as root.'

# ── Relative path rejected (before privileged work) ────────────
relative_status=0
"$SHARED_DIR_SRC" relative/path > "$TEST_ROOT/relative.out" 2>&1 || relative_status=$?
((relative_status != 0)) || fail 'relative path did not fail'
require_output "$TEST_ROOT/relative.out" 'The path must be absolute'

# ── Invalid option fails before privileged work ────────────────
invalid_status=0
"$SHARED_DIR_SRC" --unknown > "$TEST_ROOT/invalid.out" 2>&1 || invalid_status=$?
((invalid_status != 0)) || fail 'invalid option did not fail'
require_output "$TEST_ROOT/invalid.out" 'Invalid option: --unknown'

# ── Missing wheel group stops before mutation ──────────────────
missing_group="$TEST_ROOT/missing-group"
missing_log="$TEST_ROOT/missing-group.log"
: > "$missing_log"
build_fixture "$missing_group" "$missing_log"
cat > "$missing_group/bin/getent" <<'EOF'
#!/usr/bin/env bash
exit 2
EOF
chmod +x "$missing_group/bin/getent"

missing_group_status=0
run_with_path "$missing_group" "$TEST_ROOT/missing-group.out" \
  "$missing_group/var/share" || missing_group_status=$?
((missing_group_status != 0)) || fail 'missing wheel group did not fail'
require_output "$TEST_ROOT/missing-group.out" "Group 'wheel' does not exist"
[[ ! -e $missing_group/var/share ]] || fail 'missing group still created the directory'

# ── Happy path: units, fix script, watcher ─────────────────────
happy="$TEST_ROOT/happy"
happy_log="$TEST_ROOT/happy.log"
: > "$happy_log"
build_fixture "$happy" "$happy_log"
target_dir="$happy/var/z"

run_with_path "$happy" "$TEST_ROOT/happy.out" "$target_dir" || \
  fail "happy path failed: $(cat "$TEST_ROOT/happy.out")"

require_output "$TEST_ROOT/happy.out" 'Configuration completed successfully.'
require_output "$TEST_ROOT/happy.out" "Directory:            $target_dir"
require_output "$TEST_ROOT/happy.out" 'Group:                wheel'
require_output "$TEST_ROOT/happy.out" 'Base permissions:     2770 (SGID, no sticky bit)'
require_output "$TEST_ROOT/happy.out" 'z-perms.service'
require_output "$TEST_ROOT/happy.out" 'z-perms.timer'

require_file "$happy/usr/local/bin/fix_shared_dir_perms.sh"
require_file "$happy/usr/local/bin/z-perms_watcher.sh"
require_file "$happy/etc/systemd/system/z-perms.service"
require_file "$happy/etc/systemd/system/z-perms.timer"
[[ -d $target_dir ]] || fail 'shared directory was not created'

grep -Fq 'fix_shared_dir_perms.sh' "$happy/usr/local/bin/z-perms_watcher.sh" || \
  fail 'watcher does not invoke the fix script'
grep -Fq "Description=Monitors $target_dir" "$happy/etc/systemd/system/z-perms.service" || \
  fail 'service unit missing directory description'
grep -Fq 'OnUnitActiveSec=30s' "$happy/etc/systemd/system/z-perms.timer" || \
  fail 'timer unit missing 30s interval'
grep -Fq 'systemctl daemon-reload' "$happy_log" || \
  fail 'systemctl daemon-reload was not invoked'
grep -Fq 'systemctl enable --now z-perms.service' "$happy_log" || \
  fail 'service was not enabled'
grep -Fq 'systemctl enable --now z-perms.timer' "$happy_log" || \
  fail 'timer was not enabled'
grep -Fq 'pacman' "$happy_log" && fail 'smoke test invoked pacman' || true

# ── Fix script: mask completa e idempotencia ───────────────────
fix_script="$happy/usr/local/bin/fix_shared_dir_perms.sh"
grep -Fq 'setfacl -m g:"$GROUP":rwx -m m::rwx' "$fix_script" || \
  fail 'fix script does not repair the access ACL mask'
grep -Fq 'setfacl -d -m g:"$GROUP":rwx -m m::rwx' "$fix_script" || \
  fail 'fix script does not repair the default ACL mask'

if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then
  # PATH real: los fixtures exportan stubs de getfacl/setfacl/chmod.
  real_path="/usr/bin:/bin"
  test_group="$(id -gn)"
  acl_root="$TEST_ROOT/acl"
  mkdir -p "$acl_root/sub"
  printf 'x\n' > "$acl_root/file.txt"
  chmod 640 "$acl_root/file.txt"; chmod 750 "$acl_root/sub"
  # El problema real: entrada de grupo rwx pero mask recortada a r-x.
  setfacl -m g:"$test_group":rwx -m m::r-x "$acl_root/file.txt" "$acl_root/sub"

  PATH="$real_path" "$fix_script" "$acl_root" "$test_group"
  PATH="$real_path" getfacl -p "$acl_root/file.txt" | grep -qx 'mask::rwx' || \
    fail 'fix script left the file mask truncated'
  PATH="$real_path" getfacl -p "$acl_root/sub" | grep -qx 'default:mask::rwx' || \
    fail 'fix script left the default mask truncated'
  [[ "$(PATH="$real_path" stat -c %a "$acl_root/sub")" == 2* ]] || \
    fail 'fix script left the dir without setgid'

  acl_before="$(PATH="$real_path" getfacl -R -p "$acl_root" 2>/dev/null)"
  PATH="$real_path" "$fix_script" "$acl_root" "$test_group"
  acl_after="$(PATH="$real_path" getfacl -R -p "$acl_root" 2>/dev/null)"
  [[ "$acl_before" == "$acl_after" ]] || fail 'fix script is not idempotent'
fi

# ── No operand configures the default directory ────────────────
default="$TEST_ROOT/default"
default_log="$TEST_ROOT/default.log"
: > "$default_log"
build_fixture "$default" "$default_log"
default_dir="$default/var/default"

run_with_path "$default" "$TEST_ROOT/default.out" || \
  fail "default path failed: $(cat "$TEST_ROOT/default.out")"
[[ -d $default_dir ]] || fail 'default shared directory was not created'
require_output "$TEST_ROOT/default.out" "Directory:            $default_dir"

# ── Custom basename drives service name ────────────────────────
custom="$TEST_ROOT/custom"
custom_log="$TEST_ROOT/custom.log"
: > "$custom_log"
build_fixture "$custom" "$custom_log"
custom_dir="$custom/var/team-share"

run_with_path "$custom" "$TEST_ROOT/custom.out" "$custom_dir" || \
  fail "custom path failed: $(cat "$TEST_ROOT/custom.out")"

require_file "$custom/etc/systemd/system/team-share-perms.service"
require_file "$custom/etc/systemd/system/team-share-perms.timer"
require_file "$custom/usr/local/bin/team-share-perms_watcher.sh"
require_output "$TEST_ROOT/custom.out" 'team-share-perms.service'

# ── Multiple targets are configured independently ──────────────
multi="$TEST_ROOT/multi"
multi_log="$TEST_ROOT/multi.log"
: > "$multi_log"
build_fixture "$multi" "$multi_log"
first_dir="$multi/var/first-share"
second_dir="$multi/var/second-share"

run_with_path "$multi" "$TEST_ROOT/multi.out" "$first_dir" "$second_dir" || \
  fail "multiple targets failed: $(cat "$TEST_ROOT/multi.out")"

require_file "$multi/etc/systemd/system/first-share-perms.service"
require_file "$multi/etc/systemd/system/second-share-perms.service"
require_file "$multi/usr/local/bin/first-share-perms_watcher.sh"
require_file "$multi/usr/local/bin/second-share-perms_watcher.sh"
require_output "$TEST_ROOT/multi.out" "Directory:            $first_dir"
require_output "$TEST_ROOT/multi.out" "Directory:            $second_dir"
grep -Fq "SHARED_DIR=\"$first_dir\"" "$multi/usr/local/bin/first-share-perms_watcher.sh" || \
  fail 'first watcher does not retain its target directory'
grep -Fq "SHARED_DIR=\"$second_dir\"" "$multi/usr/local/bin/second-share-perms_watcher.sh" || \
  fail 'second watcher does not retain its target directory'

# ── Contract: never 2775, --no-monitoring, repair & inheritance ─
check_paths=("$SHARED_DIR_SRC" "$ROOT_DIR/helper" "$ROOT_DIR/scripts")
[[ -d "$ROOT_DIR/systemd" ]] && check_paths+=("$ROOT_DIR/systemd")
if grep -rn '2775' "${check_paths[@]}" >/dev/null 2>&1; then
  fail 'product must never use mode 2775'
fi

nomon="$TEST_ROOT/nomon"
nomon_log="$TEST_ROOT/nomon.log"
: > "$nomon_log"
build_fixture "$nomon" "$nomon_log"
nomon_dir="$nomon/var/pixel-art"

run_with_path "$nomon" "$TEST_ROOT/nomon.out" --no-monitoring "$nomon_dir" || \
  fail "no-monitoring create failed: $(cat "$TEST_ROOT/nomon.out")"
[[ -d $nomon_dir ]] || fail '--no-monitoring did not create target directory'
grep -Fq "chown root:wheel $nomon_dir" "$nomon_log" || \
  fail '--no-monitoring did not set root:wheel owner'
grep -Fq "chmod 2770 $nomon_dir" "$nomon_log" || \
  fail '--no-monitoring did not set mode 2770'
grep -Fq "setfacl -m g:wheel:rwx -m m::rwx $nomon_dir" "$nomon_log" || \
  fail '--no-monitoring did not set access ACL'
grep -Fq "setfacl -d -m g:wheel:rwx -m m::rwx $nomon_dir" "$nomon_log" || \
  fail '--no-monitoring did not set default ACL'
[[ ! -e $nomon/etc/systemd/system/pixel-art-perms.service ]] || \
  fail '--no-monitoring unexpectedly installed a systemd service'
[[ ! -e $nomon/usr/local/bin/pixel-art-perms_watcher.sh ]] || \
  fail '--no-monitoring unexpectedly installed a watcher'
grep -Fq 'systemctl' "$nomon_log" && fail '--no-monitoring invoked systemctl' || true

if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then
  real_path="/usr/bin:/bin"
  test_group="$(id -gn)"
  inherit_root="$TEST_ROOT/inherit"
  mkdir -p "$inherit_root/clone/.git"
  printf 'keep-me\n' > "$inherit_root/clone/README.md"
  printf 'ref: refs/heads/main\n' > "$inherit_root/clone/.git/HEAD"
  chmod 2775 "$inherit_root"
  chmod 0755 "$inherit_root/clone"
  chmod 0644 "$inherit_root/clone/README.md"
  chmod 0600 "$inherit_root/clone/.git/HEAD"

  PATH="$real_path" "$fix_script" "$inherit_root" "$test_group"
  [[ "$(PATH="$real_path" stat -c %a "$inherit_root")" == "2770" ]] || \
    fail "fix script did not strip 2775 to 2770 (got $(PATH="$real_path" stat -c %a "$inherit_root"))"
  [[ "$(cat "$inherit_root/clone/README.md")" == "keep-me" ]] || \
    fail 'fix script altered existing clone content'
  [[ "$(PATH="$real_path" stat -c %a "$inherit_root/clone/.git/HEAD")" == "600" ]] || \
    fail 'fix script mutated .git internals'

  # A brand new file inside the repaired directory inherits group and ACL.
  printf 'fresh\n' > "$inherit_root/new-file.txt"
  [[ "$(PATH="$real_path" stat -c %G "$inherit_root/new-file.txt")" == "$test_group" ]] || \
    fail 'new file did not inherit group'
  PATH="$real_path" getfacl -p "$inherit_root/new-file.txt" | grep -q "^group:${test_group}:rwx" || \
    fail 'new file did not inherit group ACL'
fi

# ── Mountpoints are never touched; /z-drive/cloud only if not mounted ─
mp="$TEST_ROOT/mountpoint"
mp_log="$TEST_ROOT/mountpoint.log"
: > "$mp_log"
build_fixture "$mp" "$mp_log"
mounted_cloud="$mp/var/z-drive/cloud"
unmounted_cloud="$mp/var/z-drive-unmounted/cloud"
mkdir -p "$mounted_cloud"
cat > "$mp/bin/mountpoint" <<EOF
#!/usr/bin/env bash
[[ \${2:-} == "$mounted_cloud" ]] && exit 0
exit 1
EOF
chmod +x "$mp/bin/mountpoint"

run_with_path "$mp" "$TEST_ROOT/mp-mounted.out" --no-monitoring "$mounted_cloud" || \
  fail "mountpoint skip failed: $(cat "$TEST_ROOT/mp-mounted.out")"
grep -Fq "$mounted_cloud" "$mp_log" && fail 'installer mutated a mountpoint' || true

run_with_path "$mp" "$TEST_ROOT/mp-unmounted.out" --no-monitoring "$unmounted_cloud" || \
  fail "unmounted cloud failed: $(cat "$TEST_ROOT/mp-unmounted.out")"
[[ -d $unmounted_cloud ]] || fail 'unmounted /z-drive/cloud was not created'
grep -Fq "chmod 2770 $unmounted_cloud" "$mp_log" || \
  fail 'unmounted /z-drive/cloud did not receive mode 2770'

# ── Workstation exclusions on /z, /z-drive, and other roots ────
if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then
  real_path="/usr/bin:/bin"
  test_group="$(id -gn)"

  excl_z="$TEST_ROOT/excl/z"
  mkdir -p "$excl_z/.git" "$excl_z/.atlas" "$excl_z/work"
  printf 'g\n' > "$excl_z/.git/config"
  printf 'a\n' > "$excl_z/.atlas/state"
  printf 'w\n' > "$excl_z/work/note.txt"
  chmod 0600 "$excl_z/.git/config" "$excl_z/.atlas/state" "$excl_z/work/note.txt"
  setfacl -m g:"$test_group":rwx -m m::r-x "$excl_z/work/note.txt"

  PATH="$real_path" "$ROOT_DIR/scripts/fix_shared_dir_perms.sh" "$excl_z" "$test_group"
  [[ "$(PATH="$real_path" stat -c %a "$excl_z/.git/config")" == "600" ]] || \
    fail '/z repair touched .git exclusion'
  [[ "$(PATH="$real_path" stat -c %a "$excl_z/.atlas/state")" == "600" ]] || \
    fail '/z repair touched .atlas exclusion'
  PATH="$real_path" getfacl -p "$excl_z/work/note.txt" | grep -qx 'mask::rwx' || \
    fail '/z repair did not fix non-excluded file'

  excl_zd="$TEST_ROOT/excl/z-drive"
  mkdir -p "$excl_zd/.git" "$excl_zd/.atlas" "$excl_zd/cloud" "$excl_zd/.sync-state" "$excl_zd/tries"
  printf 'g\n' > "$excl_zd/.git/config"
  printf 'a\n' > "$excl_zd/.atlas/state"
  printf 'c\n' > "$excl_zd/cloud/remote.txt"
  printf 's\n' > "$excl_zd/.sync-state/db"
  printf 't\n' > "$excl_zd/tries/doc.txt"
  chmod 0600 \
    "$excl_zd/.git/config" \
    "$excl_zd/.atlas/state" \
    "$excl_zd/cloud/remote.txt" \
    "$excl_zd/.sync-state/db" \
    "$excl_zd/tries/doc.txt"

  PATH="$real_path" "$ROOT_DIR/scripts/fix_shared_dir_perms.sh" "$excl_zd" "$test_group"
  [[ "$(PATH="$real_path" stat -c %a "$excl_zd/.git/config")" == "600" ]] || \
    fail '/z-drive repair touched .git exclusion'
  [[ "$(PATH="$real_path" stat -c %a "$excl_zd/.atlas/state")" == "600" ]] || \
    fail '/z-drive repair touched .atlas exclusion'
  [[ "$(PATH="$real_path" stat -c %a "$excl_zd/cloud/remote.txt")" == "600" ]] || \
    fail '/z-drive repair touched cloud exclusion'
  [[ "$(PATH="$real_path" stat -c %a "$excl_zd/.sync-state/db")" == "600" ]] || \
    fail '/z-drive repair touched .sync-state exclusion'
  PATH="$real_path" getfacl -p "$excl_zd/tries/doc.txt" | grep -qx 'mask::rwx' || \
    fail '/z-drive repair did not fix non-excluded file'
fi

# ── /opt/src owner exception & /z/pj-omarchy recursive ACL repair ─
optsrc="$TEST_ROOT/optsrc"
optsrc_log="$TEST_ROOT/optsrc.log"
: > "$optsrc_log"
build_fixture "$optsrc" "$optsrc_log"

run_with_path "$optsrc" "$TEST_ROOT/optsrc-flag.out" --no-monitoring --owner niri "$optsrc/opt/src" || \
  fail "/opt/src --owner failed: $(cat "$TEST_ROOT/optsrc-flag.out")"
grep -Fq "chown niri:wheel $optsrc/opt/src" "$optsrc_log" || \
  fail '/opt/src did not keep --owner niri:wheel'
grep -Fq "chmod 2770 $optsrc/opt/src" "$optsrc_log" || \
  fail '/opt/src did not get mode 2770'

: > "$optsrc_log"
env PATH="$optsrc/bin:/usr/bin:/bin" BUILD_USER=clavisbuilder \
  bash "$optsrc/shared_dir" --no-monitoring "$optsrc/env-build/opt/src" > "$TEST_ROOT/optsrc-build.out" 2>&1 || \
  fail "/opt/src BUILD_USER failed: $(cat "$TEST_ROOT/optsrc-build.out")"
grep -Fq "chown clavisbuilder:wheel $optsrc/env-build/opt/src" "$optsrc_log" || \
  fail '/opt/src did not honor BUILD_USER'

: > "$optsrc_log"
env PATH="$optsrc/bin:/usr/bin:/bin" SUDO_USER=roberto \
  bash "$optsrc/shared_dir" --no-monitoring "$optsrc/env-sudo/opt/src" > "$TEST_ROOT/optsrc-sudo.out" 2>&1 || \
  fail "/opt/src SUDO_USER failed: $(cat "$TEST_ROOT/optsrc-sudo.out")"
grep -Fq "chown roberto:wheel $optsrc/env-sudo/opt/src" "$optsrc_log" || \
  fail '/opt/src did not honor SUDO_USER'

if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then
  real_path="/usr/bin:/bin"
  test_group="$(id -gn)"
  omarchy_root="$TEST_ROOT/omarchy/z/pj-omarchy"
  mkdir -p "$omarchy_root/fo-omarchy/nested" "$omarchy_root/fo-omarchy/.git"
  printf 'code\n' > "$omarchy_root/fo-omarchy/nested/app.sh"
  printf 'ref: refs/heads/main\n' > "$omarchy_root/fo-omarchy/.git/HEAD"
  chmod 0700 "$omarchy_root/fo-omarchy/nested"
  chmod 0600 "$omarchy_root/fo-omarchy/nested/app.sh" "$omarchy_root/fo-omarchy/.git/HEAD"
  setfacl -m g:"$test_group":rwx -m m::r-x "$omarchy_root/fo-omarchy/nested/app.sh"

  PATH="$real_path" "$ROOT_DIR/scripts/fix_shared_dir_perms.sh" "$omarchy_root" "$test_group"
  PATH="$real_path" getfacl -p "$omarchy_root/fo-omarchy/nested/app.sh" | grep -qx 'mask::rwx' || \
    fail '/z/pj-omarchy recursive repair did not fix nested file ACL mask'
  PATH="$real_path" getfacl -p "$omarchy_root/fo-omarchy/nested" | grep -qx 'default:mask::rwx' || \
    fail '/z/pj-omarchy recursive repair did not fix nested dir default ACL'
  [[ "$(PATH="$real_path" stat -c %a "$omarchy_root/fo-omarchy/nested")" == 2* ]] || \
    fail '/z/pj-omarchy recursive repair did not set setgid on nested dir'
  [[ "$(PATH="$real_path" stat -c %a "$omarchy_root/fo-omarchy/.git/HEAD")" == "600" ]] || \
    fail '/z/pj-omarchy recursive repair mutated .git internals'
fi

# ── Full slice (--slice) and continuous repair assets ──────────
slice="$TEST_ROOT/slice"
slice_log="$TEST_ROOT/slice.log"
: > "$slice_log"
build_fixture "$slice" "$slice_log"
slice_fs="$slice/fs"
mkdir -p \
  "$slice_fs/z-drive/cloud" \
  "$slice_fs/z/pj-omarchy/fo-omarchy" \
  "$slice_fs/z/wallpaper-collection/video_originals" \
  "$slice_fs/z-drive/.sync-state" \
  "$slice_fs/z-drive/synchub-pull" \
  "$slice/home/testuser/.config/rclone" \
  "$slice_fs/etc/skel/.config/rclone"
# Force non-2770 mode so the test verifies drift repair even when TEST_ROOT
# lives under a setgid parent directory (e.g. /zt/.tmp).
chmod 0755 \
  "$slice_fs/z/pj-omarchy" \
  "$slice_fs/z/wallpaper-collection/video_originals" \
  "$slice_fs/z-drive/.sync-state" \
  "$slice_fs/z-drive/synchub-pull"
ln -sfn /etc/rclone/rclone.conf "$slice/home/testuser/.config/rclone/rclone.conf"
ln -sfn /etc/rclone/rclone.conf "$slice_fs/etc/skel/.config/rclone/rclone.conf"

# Stub /z-drive/cloud as mounted so --slice skips touching it.
cat > "$slice/bin/mountpoint" <<EOF
#!/usr/bin/env bash
[[ \${2:-} == "$slice_fs/z-drive/cloud" ]] && exit 0
exit 1
EOF
chmod +x "$slice/bin/mountpoint"

run_with_path "$slice" "$TEST_ROOT/slice.out" --slice --root "$slice_fs" --owner niri || \
  fail "--slice failed: $(cat "$TEST_ROOT/slice.out")"

slice_dirs=(
  /z /z/nvims /z/wallpaper-collection /z/android-projects
  /z-home-repos /zt /z-drive /z-drive/tries /z-drive/vaughan
  /z-drive/idalia /z-drive/uploads-gracie /z-drive/boveda /opt/android-sdk
  /z/pixel-art /z/kaku-board /z/kaku-board-sync /z/vaults /z/appimages
  /z/sincronizacion-backup /z/haku-subq-setup /z/repos /z/bare
  /z/PJ-NIRI-rf-omarchy-workstation /z/wallpaper-collection/favorites
  /z-home-repos/.bare /z-home-repos/repos /zt/.tmp /zt/subq-setup
  /zt/yt-downloads /opt/src
)
for rel_dir in "${slice_dirs[@]}"; do
  [[ -d "$slice_fs$rel_dir" ]] || fail "--slice did not create $rel_dir"
  grep -Fq "chmod 2770 $slice_fs$rel_dir" "$slice_log" || \
    fail "--slice did not apply 2770 to $rel_dir"
done
grep -Fq "chown niri:wheel $slice_fs/opt/src" "$slice_log" || \
  fail '--slice did not apply owner exception to /opt/src'
grep -Fq "$slice_fs/z-drive/cloud" "$slice_log" && \
  fail '--slice mutated mounted /z-drive/cloud' || true

# When /z-drive/cloud is NOT a mountpoint, --slice creates it with the contract.
slice_unmounted="$TEST_ROOT/slice-unmounted"
slice_unmounted_log="$TEST_ROOT/slice-unmounted.log"
: > "$slice_unmounted_log"
build_fixture "$slice_unmounted" "$slice_unmounted_log"
cat > "$slice_unmounted/bin/mountpoint" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$slice_unmounted/bin/mountpoint"

run_with_path "$slice_unmounted" "$TEST_ROOT/slice-unmounted.out" \
  --slice --no-monitoring --root "$slice_unmounted/fs" --owner niri || \
  fail "--slice (unmounted cloud) failed: $(cat "$TEST_ROOT/slice-unmounted.out")"
[[ -d "$slice_unmounted/fs/z-drive/cloud" ]] || \
  fail '--slice did not create unmounted /z-drive/cloud'
grep -Fq "chmod 2770 $slice_unmounted/fs/z-drive/cloud" "$slice_unmounted_log" || \
  fail '--slice did not apply 2770 to unmounted /z-drive/cloud'

# Existing third-party folders receive the contract too (either directly or
# already converged by the parent directory repair pass).
for extra_dir in \
  /z/pj-omarchy \
  /z/wallpaper-collection/video_originals \
  /z-drive/.sync-state \
  /z-drive/synchub-pull; do
  if ! grep -Fq "chmod 2770 $slice_fs$extra_dir" "$slice_log"; then
    [[ "$(stat -c '%a' "$slice_fs$extra_dir")" == "2770" ]] || \
      fail "--slice did not apply contract to existing $extra_dir"
  fi
done

# Continuous repair units are installed by --slice without forcing enablement.
for unit in z-perms z-drive-perms z-home-repos-perms zt-perms android-projects-perms android-sdk-perms; do
  require_file "$slice/usr/local/bin/${unit}_watcher.sh"
  require_file "$slice/etc/systemd/system/${unit}.service"
  require_file "$slice/etc/systemd/system/${unit}.timer"
done
require_file "$slice/usr/local/bin/fix_shared_dir_perms.sh"
grep -Fq 'systemctl enable' "$slice_log" && \
  fail '--slice must not decide unit enablement on the machine' || true

# Product repo ships the continuous repair assets directly for packaging.
require_file "$ROOT_DIR/scripts/fix_shared_dir_perms.sh"
for unit in z-perms z-drive-perms z-home-repos-perms zt-perms android-projects-perms android-sdk-perms; do
  require_file "$ROOT_DIR/scripts/${unit}_watcher.sh"
  require_file "$ROOT_DIR/systemd/${unit}.service"
  require_file "$ROOT_DIR/systemd/${unit}.timer"
  grep -Fq "ExecStart=/usr/local/bin/${unit}_watcher.sh" "$ROOT_DIR/systemd/${unit}.service" || \
    fail "systemd/${unit}.service does not point to its watcher"
  grep -Fq 'OnUnitActiveSec=30s' "$ROOT_DIR/systemd/${unit}.timer" || \
    fail "systemd/${unit}.timer missing 30s interval"
done
grep -Fq '(\.git|\.atlas|\.Trash)' "$ROOT_DIR/scripts/z-perms_watcher.sh" || \
  fail 'z-perms_watcher.sh missing workstation exclusions'
grep -Fq '(\.git|\.atlas|cloud|\.sync-state|\.Trash)' "$ROOT_DIR/scripts/z-drive-perms_watcher.sh" || \
  fail 'z-drive-perms_watcher.sh missing workstation exclusions'

# --slice clones the slice repos from the current workstation remotes.
declare -A slice_clone_remotes=(
  [/z/rf-dotfiles]=https://github.com/robert-flo/rf-dotfiles.git
  [/z/wallpaper-collection]=https://github.com/robert-flo/wallpaper-collection.git
  [/z/pj-omarchy]=https://github.com/robert-flo/pj-omarchy.git
  [/z/nyxuri]=https://github.com/robert-flo/PJ-NIRI-fo-nyxuri.git
  [/z/nyxuri-upstream]=https://github.com/ech678/Nyxuri.git
  [/z/nvims/rvim]=https://github.com/robert-flo/rvim.git
  [/z/nvims/dotfiles-craftzdog]=https://github.com/robert-flo/dotfiles-craftzdog.git
  [/z/nvims/nvim2k]=https://github.com/2KAbhishek/nvim2k.git
)
for rel_dir in "${!slice_clone_remotes[@]}"; do
  [[ -d "$slice_fs$rel_dir/.git" ]] || fail "--slice did not clone $rel_dir"
  grep -Fq "${slice_clone_remotes[$rel_dir]}" "$slice_log" || \
    fail "--slice did not clone $rel_dir from ${slice_clone_remotes[$rel_dir]}"
  [[ "$(cat "$slice_fs$rel_dir/.git/remote-url")" == "${slice_clone_remotes[$rel_dir]}" ]] || \
    fail "--slice cloned $rel_dir from the wrong remote"
done
grep -Fq 'https://github.com/robert-flo/PJ-NIRI-fo-nyxuri.git' "$slice_log" || \
  fail '--slice missing nyxuri personal remote'
grep -Fq ' -b personal ' "$slice_log" || \
  fail '--slice did not clone personal branches from the current scripts'

# Existing clones are left in place.
skip_clone="$TEST_ROOT/skip-clone"
skip_clone_log="$TEST_ROOT/skip-clone.log"
: > "$skip_clone_log"
build_fixture "$skip_clone" "$skip_clone_log"
cat > "$skip_clone/bin/mountpoint" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$skip_clone/bin/mountpoint"
mkdir -p "$skip_clone/fs/z/rf-dotfiles/.git"
printf 'keep-me\n' > "$skip_clone/fs/z/rf-dotfiles/.git/KEEPME"
printf 'https://example.invalid/already-cloned.git\n' > \
  "$skip_clone/fs/z/rf-dotfiles/.git/remote-url"
run_with_path "$skip_clone" "$TEST_ROOT/skip-clone.out" \
  --slice --no-monitoring --root "$skip_clone/fs" || \
  fail "--slice skip-clone failed: $(cat "$TEST_ROOT/skip-clone.out")"
[[ -f $skip_clone/fs/z/rf-dotfiles/.git/KEEPME ]] || \
  fail '--slice overwrote an existing clone'
grep -E 'git clone.*rf-dotfiles' "$skip_clone_log" && \
  fail '--slice cloned over an existing /z/rf-dotfiles' || true
[[ "$(cat "$skip_clone/fs/z/rf-dotfiles/.git/remote-url")" == \
  'https://example.invalid/already-cloned.git' ]] || \
  fail '--slice replaced the remote of an existing clone'

# Home and /etc/skel links into /z-drive, Android SDK, wallpapers, Neovim names.
declare -A zdrive_links=(
  [_boveda]=/z-drive/boveda
  [Cloud]=/z-drive/cloud
  [Idalia]=/z-drive/idalia
  [Uploads-Gracie]=/z-drive/uploads-gracie
  [Vaughan]=/z-drive/vaughan
  [Work/tries]=/z-drive/tries
  [Android/Sdk]=/opt/android-sdk
)
for rel_link in "${!zdrive_links[@]}"; do
  require_symlink "$slice/home/testuser/$rel_link" "$slice_fs${zdrive_links[$rel_link]}"
  require_symlink "$slice_fs/etc/skel/$rel_link" "$slice_fs${zdrive_links[$rel_link]}"
  [[ ! -e $slice/etc/skel/$rel_link && ! -L $slice/etc/skel/$rel_link ]] || \
    fail "--slice --root leaked $rel_link outside --root into host /etc/skel"
done
require_symlink "$slice/home/testuser/.local/share/clavis/wallpapers/video" \
  "$slice_fs/z/wallpaper-collection/video"
require_symlink "$slice_fs/etc/skel/.local/share/clavis/wallpapers/video" \
  "$slice_fs/z/wallpaper-collection/video"
require_symlink "$slice_fs/z/fo-omarchy" "$slice_fs/z/pj-omarchy/fo-omarchy"
require_symlink "$slice_fs/z/fork-docs" "$slice_fs/z/pj-omarchy/rf-fork-docs"
require_symlink "$slice_fs/z/nvims/nvim" "$slice_fs/z/nvims/rvim"
require_symlink "$slice_fs/z/nvims/2kvim" "$slice_fs/z/nvims/nvim2k"
require_symlink "$slice_fs/z/nvims/cvim" \
  "$slice_fs/z/nvims/dotfiles-craftzdog/dot_config/nvim"

# chezmoi/synchub rclone links stay untouched.
require_symlink "$slice/home/testuser/.config/rclone/rclone.conf" \
  /etc/rclone/rclone.conf
require_symlink "$slice_fs/etc/skel/.config/rclone/rclone.conf" \
  /etc/rclone/rclone.conf

# Neovim wrappers land under --root /usr/local/bin without leaking to host.
for wrapper in nvim rvim cvim 2kvim craftvim; do
  require_file "$slice_fs/usr/local/bin/$wrapper"
  [[ ! -e $slice/usr/local/bin/$wrapper ]] || \
    fail "--slice --root leaked wrapper $wrapper outside --root"
  grep -Fq 'XDG_CONFIG_DIRS="/z/nvims:' "$slice_fs/usr/local/bin/$wrapper" || \
    fail "wrapper $wrapper missing XDG_CONFIG_DIRS=/z/nvims"
done
grep -Fq 'NVIM_APPNAME="${NVIM_APPNAME:-rvim}"' "$slice_fs/usr/local/bin/nvim" || \
  fail 'nvim wrapper is not the default rvim wrapper'
grep -Fq 'NVIM_APPNAME="rvim"' "$slice_fs/usr/local/bin/rvim" || \
  fail 'rvim wrapper missing NVIM_APPNAME'
grep -Fq 'NVIM_APPNAME="cvim"' "$slice_fs/usr/local/bin/cvim" || \
  fail 'cvim wrapper missing NVIM_APPNAME'
grep -Fq 'NVIM_APPNAME="2kvim"' "$slice_fs/usr/local/bin/2kvim" || \
  fail '2kvim wrapper missing NVIM_APPNAME'
grep -Fq 'NVIM_APPNAME="cvim"' "$slice_fs/usr/local/bin/craftvim" || \
  fail 'craftvim wrapper missing NVIM_APPNAME'

# Android environment lands under --root without leaking to host.
require_file "$slice_fs/etc/environment.d/10-android.conf"
require_file "$slice_fs/etc/profile.d/android.sh"
require_file "$slice_fs/etc/fish/conf.d/android.fish"
[[ ! -e $slice/etc/environment.d/10-android.conf ]] || \
  fail '--slice --root leaked 10-android.conf outside --root'
grep -Fq 'ANDROID_HOME=/opt/android-sdk' "$slice_fs/etc/environment.d/10-android.conf" || \
  fail 'ANDROID_HOME missing from environment.d'
grep -Fq 'ANDROID_PROJECTS_DIR=/z/android-projects' \
  "$slice_fs/etc/environment.d/10-android.conf" || \
  fail 'ANDROID_PROJECTS_DIR missing from environment.d'
grep -Fq 'ANDROID_HOME="/opt/android-sdk"' "$slice_fs/etc/profile.d/android.sh" || \
  fail 'ANDROID_HOME missing from profile.d'
grep -Fq 'ANDROID_PROJECTS_DIR="/z/android-projects"' \
  "$slice_fs/etc/profile.d/android.sh" || \
  fail 'ANDROID_PROJECTS_DIR missing from profile.d'

# git safe.directory for the shared roots.
for safe_path in /z '/z/*' /z-drive '/z-drive/*' /zt '/zt/*' \
  /z-home-repos '/z-home-repos/*' /opt/android-sdk '/opt/android-sdk/*' \
  /z/android-projects '/z/android-projects/*' /opt/src '/opt/src/*'; do
  grep -Fq "safe.directory $slice_fs$safe_path" "$slice_log" || \
    fail "--slice did not mark $safe_path as a git safe.directory"
done

# XDG trash on the shared tops and per-user freedesktop mountpoint trash.
for trash_root in /z /z-drive /zt /z-home-repos /opt/android-sdk /z/android-projects; do
  [[ -d $slice_fs$trash_root/.Trash ]] || \
    fail "--slice did not create XDG trash at $trash_root/.Trash"
  trash_mode="$(stat -c %a "$slice_fs$trash_root/.Trash")"
  [[ $trash_mode == *770 || $trash_mode == 1777 || $trash_mode == 3770 ]] || \
    fail "--slice trash at $trash_root/.Trash has mode $trash_mode"
done

[[ -d $slice_fs/.Trash-1000/files && -d $slice_fs/.Trash-1000/info ]] || \
  fail '--slice did not create freedesktop per-user mountpoint trash .Trash-1000/{files,info}'
[[ "$(stat -c %a "$slice_fs/.Trash-1000")" == 700 ]] || \
  fail '--slice .Trash-1000 does not have mode 0700'
grep -Fq "chown 1000:1000 $slice_fs/.Trash-1000 $slice_fs/.Trash-1000/files $slice_fs/.Trash-1000/info" "$slice_log" || \
  fail '--slice did not chown .Trash-1000 to 1000:1000'

# Home subdirectories and symlinks created for wheel members are chowned to the user.
for owned_rel in Work Android .config/noctalia Pictures/Wallpapers .local/share/clavis/wallpapers Cloud; do
  grep -Fq "chown -h 1000:1000 $slice/home/testuser/$owned_rel" "$slice_log" || \
    fail "--slice did not chown -h $owned_rel to 1000:1000"
done

# ── Slice links: empty dir, occupied dir, retargeted symlink, --root homes ─
links="$TEST_ROOT/links"
links_log="$TEST_ROOT/links.log"
: > "$links_log"
build_fixture "$links" "$links_log"
links_fs="$links/fs"
empty_home="$links/home/testuser"
full_home="$links/home/fulluser"
relink_home="$links/home/relinkuser"
file_home="$links/home/fileuser"
full_tries="$full_home/Work/tries"
file_tries="$file_home/Work/tries"
omarchy_host_existed=0
[[ -e /home/omarchy ]] && omarchy_host_existed=1

mkdir -p \
  "$empty_home/Work/tries" \
  "$full_tries" \
  "$relink_home/Work" \
  "$file_home/Work" \
  "$links_fs/home/omarchy/Work/tries"
printf 'keep-me\n' > "$full_tries/note.txt"
ln -sfn /wrong-tries-target "$relink_home/Work/tries"
printf 'not-a-link\n' > "$file_tries"

cat > "$links/bin/getent" <<EOF
#!/usr/bin/env bash
if [[ \${1:-} == group && \${2:-} == wheel ]]; then
  printf 'wheel:x:10:root,testuser,fulluser,relinkuser,fileuser,omarchy\\n'
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == testuser ]]; then
  printf 'testuser:x:1000:1000:Test:%s:/bin/bash\\n' "$empty_home"
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == fulluser ]]; then
  printf 'fulluser:x:1002:1002:Full:%s:/bin/bash\\n' "$full_home"
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == relinkuser ]]; then
  printf 'relinkuser:x:1003:1003:Relink:%s:/bin/bash\\n' "$relink_home"
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == fileuser ]]; then
  printf 'fileuser:x:1004:1004:File:%s:/bin/bash\\n' "$file_home"
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == omarchy ]]; then
  printf 'omarchy:x:1001:1001:Omarchy:/home/omarchy:/bin/bash\\n'
  exit 0
fi
if [[ \${1:-} == passwd && \${2:-} == root ]]; then
  printf 'root:x:0:0:root:%s:/bin/bash\\n' "$links/root"
  exit 0
fi
exit 2
EOF
chmod +x "$links/bin/getent"
cat > "$links/bin/mountpoint" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$links/bin/mountpoint"

run_with_path "$links" "$TEST_ROOT/links.out" \
  --slice --no-monitoring --root "$links_fs" || \
  fail "--slice link replacement failed: $(cat "$TEST_ROOT/links.out")"

require_symlink "$empty_home/Work/tries" "$links_fs/z-drive/tries"
require_symlink "$relink_home/Work/tries" "$links_fs/z-drive/tries"
require_symlink "$links_fs/home/omarchy/Work/tries" "$links_fs/z-drive/tries"
require_symlink "$links_fs/etc/skel/Work/tries" "$links_fs/z-drive/tries"

[[ -d $full_tries && ! -L $full_tries ]] || \
  fail '--slice replaced a non-empty Work/tries directory'
[[ "$(cat "$full_tries/note.txt")" == "keep-me" ]] || \
  fail '--slice mutated contents of a non-empty Work/tries directory'
require_output "$TEST_ROOT/links.out" \
  "Not replacing existing path $full_tries with a symlink."

[[ -f $file_tries && ! -L $file_tries ]] || \
  fail '--slice replaced a non-symlink Work/tries file'
[[ "$(cat "$file_tries")" == "not-a-link" ]] || \
  fail '--slice mutated a non-symlink Work/tries file'
require_output "$TEST_ROOT/links.out" \
  "Not replacing existing path $file_tries with a symlink."

[[ ! -e $links/etc/skel/Work/tries && ! -L $links/etc/skel/Work/tries ]] || \
  fail '--slice --root leaked Work/tries into host /etc/skel'
if ((omarchy_host_existed == 0)); then
  [[ ! -e /home/omarchy ]] || fail '--slice --root wrote host /home/omarchy'
fi

# Idempotency (second run): when owner, mode 2770, and ACLs already match,
# apply_directory_contract must not run chown/chmod/setfacl or write ACL backups.
idem="$TEST_ROOT/idem"
idem_log="$TEST_ROOT/idem.log"
idem_dir="$idem/z"
mkdir -p "$idem_dir"
build_fixture "$idem" "$idem_log"
cat > "$idem/bin/stat" <<'EOF'
#!/usr/bin/env bash
case "${2:-}" in
  %U:%G) printf 'root:wheel\n' ;;
  %a) printf '2770\n' ;;
  *) /usr/bin/stat "$@" ;;
esac
EOF
cat > "$idem/bin/getfacl" <<'EOF'
#!/usr/bin/env bash
cat <<'ACL'
user::rwx
group::rwx
group:wheel:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:wheel:rwx
default:mask::rwx
default:other::---
ACL
EOF
chmod +x "$idem/bin/stat" "$idem/bin/getfacl"

run_with_path "$idem" "$TEST_ROOT/idem.out" --no-monitoring "$idem_dir" || \
  fail "idempotent run failed: $(cat "$TEST_ROOT/idem.out")"
[[ ! -s $idem_log ]] || \
  fail "idempotent run mutated converged directory: $(cat "$idem_log")"
if compgen -G "$idem/tmp/shared_dir_acl_backup_*" >/dev/null; then
  fail 'idempotent run created an ACL backup for a converged directory'
fi
require_output "$TEST_ROOT/idem.out" 'Directory already converged; no changes applied.'

# Partial drift: only mode is wrong; owner and ACLs must not be rewritten.
: > "$idem_log"
cat > "$idem/bin/stat" <<'EOF'
#!/usr/bin/env bash
case "${2:-}" in
  %U:%G) printf 'root:wheel\n' ;;
  %a) printf '0755\n' ;;
  *) /usr/bin/stat "$@" ;;
esac
EOF
chmod +x "$idem/bin/stat"
run_with_path "$idem" "$TEST_ROOT/idem-drift.out" --no-monitoring "$idem_dir" || \
  fail "partial drift run failed: $(cat "$TEST_ROOT/idem-drift.out")"
grep -Fq "chmod 2770 $idem_dir" "$idem_log" || \
  fail 'partial drift run did not fix mode to 2770'
! grep -Fq "chown root:wheel $idem_dir" "$idem_log" || \
  fail "partial drift run ran contract chown unnecessarily: $(cat "$idem_log")"
! grep -Fq "setfacl -b $idem_dir" "$idem_log" || \
  fail "partial drift run reset ACLs unnecessarily: $(cat "$idem_log")"

printf 'PASS: shared_dir smoke contract\n'
