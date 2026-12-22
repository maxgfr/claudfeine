#!/bin/sh
# test.sh — hermetic smoke tests for the claudfeine core script.
#
# No real claude/codex/caffeinate is needed: we stub the agent and the OS
# inhibitor on PATH, so these run identically on macOS, Linux and CI.

set -eu

# The tests write rc files: never follow the developer's own locations.
unset ZDOTDIR XDG_CONFIG_HOME FEINE_TARGET FEINE_SHELL

here=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$here/claudfeine"

pass=0
fail=0

ok() {
  pass=$((pass + 1))
  printf 'ok   - %s\n' "$1"
}
no() {
  fail=$((fail + 1))
  printf 'FAIL - %s\n      expected: [%s]\n      actual:   [%s]\n' "$1" "$2" "$3"
}

eq() { # desc expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "$2" "$3"; fi
}

contains() { # desc needle haystack
  case "$3" in
    *"$2"*) ok "$1" ;;
    *) no "$1" "*$2*" "$3" ;;
  esac
}
lacks() { # desc needle haystack
  case "$3" in
    *"$2"*) no "$1" "no $2" "$3" ;;
    *) ok "$1" ;;
  esac
}

# --- build a hermetic bin dir with stubs -----------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
bin="$tmp/bin"
mkdir -p "$bin"

# stub agent: prints a marker + each argument in brackets, so that merged or split
# arguments show, exits with ${STUB_EXIT:-0}
make_agent() {
  cat >"$bin/$1" <<'EOF'
#!/bin/sh
printf 'STUB:'
[ $# -eq 0 ] || printf '[%s]' "$@"
echo
exit "${STUB_EXIT:-0}"
EOF
  chmod +x "$bin/$1"
}

# stub inhibitor: log the call, skip leading flags, then exec the wrapped command
make_inhibitor() {
  cat >"$bin/$1" <<'EOF'
#!/bin/sh
[ -z "${INHIBIT_LOG:-}" ] || echo "${0##*/} $*" >>"$INHIBIT_LOG"
while [ $# -gt 0 ]; do
  case "$1" in
    -*) shift ;;
    *) break ;;
  esac
done
exec "$@"
EOF
  chmod +x "$bin/$1"
}

make_agent claude
make_agent codex
make_inhibitor caffeinate
make_inhibitor systemd-inhibit
make_inhibitor gnome-session-inhibit

run() { # capture stdout+stderr, set RC; never aborts the suite
  set +e
  OUT=$("$@" 2>&1)
  RC=$?
  set -e
}

# --- 1. version + target wording -------------------------------------------
run "$SCRIPT" --feine-version
contains "version: names the wrapper + claude target" "claudfeine (caffeinated claude wrapper)" "$OUT"
eq "version: exit 0" 0 "$RC"

# --- 2. basename dispatch: invoked as codexfeine ---------------------------
ln -s "$SCRIPT" "$bin/codexfeine"
run "$bin/codexfeine" --feine-version
contains "dispatch: codexfeine -> codex" "codexfeine (caffeinated codex wrapper)" "$OUT"

# --- 3. FEINE_TARGET override ----------------------------------------------
run env FEINE_TARGET=codex "$SCRIPT" --feine-version
contains "FEINE_TARGET overrides target" "caffeinated codex wrapper" "$OUT"

# --- 4. help ----------------------------------------------------------------
run "$SCRIPT" --feine-help
contains "help: mentions power-cut caveat" "power cut" "$OUT"
eq "help: exit 0" 0 "$RC"

# --- 5. not-found path (claude hidden from PATH) ---------------------------
run env PATH="/usr/bin:/bin" "$SCRIPT" --continue
eq "not-found: exit 127" 127 "$RC"
contains "not-found: claude install hint" "npm install -g @anthropic-ai/claude-code" "$OUT"

run env PATH="/usr/bin:/bin" FEINE_TARGET=codex "$SCRIPT" --continue
contains "not-found: codex install hint" "npm install -g @openai/codex" "$OUT"

# --- 6. pass-through of args + exit code (via stubbed agent+inhibitor) ------
# macOS, whatever this runs on: section 9 covers Linux
mac="$tmp/mac"
mkdir -p "$mac"
printf '#!/bin/sh\necho Darwin\n' >"$mac/uname"
chmod +x "$mac/uname"
# shellcheck disable=SC2016  # a literal dollar sign
run env PATH="$mac:$bin:/usr/bin:/bin" INHIBIT_LOG="$tmp/mac.log" "$SCRIPT" foo "bar baz" "" 'q"$x' "two
lines"
# shellcheck disable=SC2016
eq "passthrough: every argument reaches the agent as it is" 'STUB:[foo][bar baz][][q"$x][two
lines]' "$OUT"
contains "passthrough: caffeinate runs the agent" "caffeinate -dims claude foo" "$(cat "$tmp/mac.log")"
eq "passthrough: exit 0 forwarded" 0 "$RC"

run env PATH="$bin:/usr/bin:/bin" STUB_EXIT=42 "$SCRIPT" hi
eq "passthrough: exit 42 forwarded" 42 "$RC"

# --- 7. install-alias: write shell aliases to the detected rc file ----------
# `codexfeine` was symlinked in section 2; add `claudfeine` so both alias
# targets resolve via `command -v` on the hermetic PATH.
ln -s "$SCRIPT" "$bin/claudfeine"
home="$tmp/home"
mkdir -p "$home"

run env PATH="$bin:/usr/bin:/bin" HOME="$home" FEINE_SHELL=zsh "$SCRIPT" --feine-install-alias
eq "install-alias: exit 0" 0 "$RC"
zrc=$(cat "$home/.zshrc")
contains "install-alias: writes claude alias" "alias claude='claudfeine'" "$zrc"
contains "install-alias: writes codex alias" "alias codex='codexfeine'" "$zrc"

# second run is idempotent: no duplicate claude alias, no clobber
run env PATH="$bin:/usr/bin:/bin" HOME="$home" FEINE_SHELL=zsh "$SCRIPT" --feine-install-alias
n=$(grep -c "alias claude=" "$home/.zshrc")
eq "install-alias: idempotent (one claude alias)" 1 "$n"

# unrecognised shell: print the alias lines, write no file
home2="$tmp/home2"
mkdir -p "$home2"
run env PATH="$bin:/usr/bin:/bin" HOME="$home2" FEINE_SHELL=tcsh "$SCRIPT" --feine-install-alias
eq "install-alias: unknown shell exit 0" 0 "$RC"
contains "install-alias: unknown shell prints manual line" "alias claude='claudfeine'" "$OUT"

# neither wrapper on PATH: refuse with a hint, write nothing
run env PATH="/usr/bin:/bin" HOME="$home2" FEINE_SHELL=zsh "$SCRIPT" --feine-install-alias
eq "install-alias: no wrapper on PATH -> exit 1" 1 "$RC"
contains "install-alias: no-wrapper hint" "on your PATH" "$OUT"

# help advertises the new command
run "$SCRIPT" --feine-help
contains "help: lists --feine-install-alias" "--feine-install-alias" "$OUT"

# the rc file is the one the shell reads: ZDOTDIR and XDG_CONFIG_HOME move it
home3="$tmp/home3"
mkdir -p "$home3/zd"
run env PATH="$bin:/usr/bin:/bin" HOME="$home3" ZDOTDIR="$home3/zd" FEINE_SHELL=zsh "$SCRIPT" --feine-install-alias
contains "install-alias: follows ZDOTDIR" "alias claude='claudfeine'" "$(cat "$home3/zd/.zshrc" 2>/dev/null || true)"
run env PATH="$bin:/usr/bin:/bin" HOME="$home3" XDG_CONFIG_HOME="$home3/xdg" FEINE_SHELL=fish "$SCRIPT" --feine-install-alias
contains "install-alias: follows XDG_CONFIG_HOME" "alias claude='claudfeine'" "$(cat "$home3/xdg/fish/config.fish" 2>/dev/null || true)"

# an existing meaning of the name is never replaced, whatever its syntax
mkdir -p "$home3/xdg/fish"
printf "alias claude 'my wrapper'\nfunction codex\nend\n" >"$home3/xdg/fish/config.fish"
before=$(cat "$home3/xdg/fish/config.fish")
run env PATH="$bin:/usr/bin:/bin" HOME="$home3" XDG_CONFIG_HOME="$home3/xdg" FEINE_SHELL=fish "$SCRIPT" --feine-install-alias
eq "install-alias: leaves fish aliases and functions alone" "$before" "$(cat "$home3/xdg/fish/config.fish")"
printf 'claude() { command claude --chrome "$@"; }\n' >"$home3/.bashrc"
run env PATH="$bin:/usr/bin:/bin" HOME="$home3" FEINE_SHELL=bash "$SCRIPT" --feine-install-alias
eq "install-alias: leaves a claude() function alone" 0 "$(grep -c 'alias claude=' "$home3/.bashrc" || true)"

# --- 8. uninstall-alias: the rc file is back to what it was -----------------
home4="$tmp/home4"
mkdir -p "$home4/dotfiles"
printf "export A=1\n\nalias ll='ls -l'\n\n" >"$home4/dotfiles/zshrc"
cp "$home4/dotfiles/zshrc" "$home4/before"
ln -s dotfiles/zshrc "$home4/.zshrc"
feine4() { run env PATH="$bin:/usr/bin:/bin" HOME="$home4" ZDOTDIR='' FEINE_SHELL=zsh "$SCRIPT" "$@"; }
feine4 --feine-install-alias
feine4 --feine-uninstall-alias
eq "uninstall-alias: exit 0" 0 "$RC"
if cmp -s "$home4/before" "$home4/dotfiles/zshrc"; then same=yes; else same=no; fi
eq "uninstall-alias: restores the rc file byte for byte" yes "$same"
if [ -L "$home4/.zshrc" ]; then link=yes; else link=no; fi
eq "uninstall-alias: keeps a symlinked rc file a symlink" yes "$link"
feine4 --feine-uninstall-alias
contains "uninstall-alias: a second run has nothing to do" "nothing to remove" "$OUT"
printf "alias claude='claudfeine'\n" >>"$home4/.zshrc"
feine4 --feine-uninstall-alias
eq "uninstall-alias: leaves an alias the user wrote" 1 "$(grep -c 'alias claude=' "$home4/.zshrc")"

# --- 9. Linux inhibitors (uname is stubbed: runs on any OS) -----------------
lin="$tmp/lin"
mkdir -p "$lin"
printf '#!/bin/sh\necho Linux\n' >"$lin/uname"
cp "$bin/claude" "$lin/claude"
# The stubs log when the lock starts and ends. INHIBIT_REFUSE names the tools
# that refuse, INHIBIT_PROBE_ONLY those that only accept `true`.
for tool in systemd-inhibit gnome-session-inhibit; do
  cat >"$lin/$tool" <<'EOF'
#!/bin/sh
tool=${0##*/}
while [ $# -gt 0 ]; do
  case "$1" in
    --inhibit | --reason) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
refuse=no
case " $INHIBIT_REFUSE " in *" $tool "*) refuse=yes ;; esac
case " $INHIBIT_PROBE_ONLY " in *" $tool "*) [ "$1" = true ] || refuse=yes ;; esac
if [ "$refuse" = yes ]; then
  echo "refused $tool" >>"$INHIBIT_LOG"
  echo "Failed to inhibit: Access denied" >&2
  exit 1
fi
echo "locked $tool" >>"$INHIBIT_LOG"
"$@"
rc=$?
echo "released $tool" >>"$INHIBIT_LOG"
exit "$rc"
EOF
  chmod +x "$lin/$tool"
done
chmod +x "$lin/uname"
# the agent also logs its run, so that the log shows what was locked meanwhile
cat >"$lin/claude" <<'EOF'
#!/bin/sh
echo "agent" >>"$INHIBIT_LOG"
printf 'STUB:'
[ $# -eq 0 ] || printf '[%s]' "$@"
echo
[ -z "${STUB_PID:-}" ] || echo "$$" >"$STUB_PID"
exit "${STUB_EXIT:-0}"
EOF
probe_only=''
linux() { # refused-tools args...
  refuse=$1
  shift
  : >"$tmp/inhibit.log"
  run env PATH="$lin:/usr/bin:/bin" INHIBIT_LOG="$tmp/inhibit.log" INHIBIT_REFUSE="$refuse" INHIBIT_PROBE_ONLY="$probe_only" STUB_EXIT=7 "$SCRIPT" "$@"
}
released() { # tool: the lock ends soon after the agent
  i=0
  while ! grep -q "^released $1\$" "$tmp/inhibit.log"; do
    i=$((i + 1))
    [ "$i" -le 50 ] || return 1
    sleep 0.1
  done
}
# during_agent: the tools whose lock was held when the agent ran
during_agent() {
  awk '/^locked / { held[$2] = 1 } /^released / { delete held[$2] }
    /^agent/ { for (t in held) printf "%s ", t; print "agent" }' "$tmp/inhibit.log"
}
linux "" a "b c"
eq "linux: the agent runs once, with its arguments" "STUB:[a][b c]" "$OUT"
eq "linux: exit code forwarded" 7 "$RC"
eq "linux: systemd-inhibit holds the lock while the agent runs" "systemd-inhibit agent" "$(during_agent)"
if released systemd-inhibit; then ok "linux: the lock ends with the agent"; else no "linux: the lock ends with the agent" released "$(cat "$tmp/inhibit.log")"; fi
linux "systemd-inhibit" a "b c"
eq "linux: a refused systemd-inhibit does not stop the agent" "STUB:[a][b c]" "$OUT"
eq "linux: gnome-session-inhibit holds the lock instead" "gnome-session-inhibit agent" "$(during_agent)"
if released gnome-session-inhibit; then ok "linux: that lock ends too"; else no "linux: that lock ends too" released "$(cat "$tmp/inhibit.log")"; fi
linux "systemd-inhibit gnome-session-inhibit" a "b c"
contains "linux: the agent still runs when every inhibitor is refused" "STUB:[a][b c]" "$OUT"
contains "linux: and the user is warned" "sleep will NOT be blocked" "$OUT"
eq "linux: exit code forwarded without an inhibitor" 7 "$RC"

# an inhibitor that accepts a first try, then refuses
probe_only="systemd-inhibit"
linux "" a "b c"
eq "linux: a late refusal of systemd-inhibit does not stop the agent" "STUB:[a][b c]" "$OUT"
eq "linux: a late refusal falls back too" "gnome-session-inhibit agent" "$(during_agent)"
probe_only="systemd-inhibit gnome-session-inhibit"
linux "" a "b c"
contains "linux: the agent runs after two late refusals" "STUB:[a][b c]" "$OUT"
contains "linux: the user is warned after two late refusals" "sleep will NOT be blocked" "$OUT"
eq "linux: exit code forwarded after two late refusals" 7 "$RC"
probe_only=''

# the agent takes the wrapper's process: a signal sent to one reaches the other
env PATH="$lin:/usr/bin:/bin" INHIBIT_LOG="$tmp/inhibit.log" INHIBIT_REFUSE='' INHIBIT_PROBE_ONLY='' STUB_PID="$tmp/pid" "$SCRIPT" >/dev/null 2>&1 &
wrapper=$!
wait "$wrapper" || true
eq "linux: the agent keeps the wrapper's process id" "$wrapper" "$(cat "$tmp/pid" 2>/dev/null)"

# --- summary ----------------------------------------------------------------
printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
