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

# --- build a hermetic bin dir with stubs -----------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
bin="$tmp/bin"
mkdir -p "$bin"

# stub agent: prints a marker + its args, exits with ${STUB_EXIT:-0}
make_agent() {
  cat >"$bin/$1" <<'EOF'
#!/bin/sh
printf 'STUB:%s\n' "$*"
exit "${STUB_EXIT:-0}"
EOF
  chmod +x "$bin/$1"
}

# stub inhibitor: skip leading flags, then exec the wrapped command
make_inhibitor() {
  cat >"$bin/$1" <<'EOF'
#!/bin/sh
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
run env PATH="$bin:/usr/bin:/bin" "$SCRIPT" foo "bar baz"
contains "passthrough: args reach the agent" "STUB:foo bar baz" "$OUT"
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
# log the call, then refuse (INHIBIT_REFUSE names the tool) or run the command
# that follows the options
for tool in systemd-inhibit gnome-session-inhibit; do
  cat >"$lin/$tool" <<'EOF'
#!/bin/sh
echo "${0##*/}" >>"$INHIBIT_LOG"
case " $INHIBIT_REFUSE " in
  *" ${0##*/} "*) echo "Failed to inhibit: Access denied" >&2; exit 1 ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --inhibit | --reason) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
exec "$@"
EOF
  chmod +x "$lin/$tool"
done
chmod +x "$lin/uname"
linux() { # refused-tools args...
  refuse=$1
  shift
  : >"$tmp/inhibit.log"
  run env PATH="$lin:/usr/bin:/bin" INHIBIT_LOG="$tmp/inhibit.log" INHIBIT_REFUSE="$refuse" STUB_EXIT=7 "$SCRIPT" "$@"
}
linux "" a "b c"
eq "linux: systemd-inhibit runs the agent once" "STUB:a b c" "$OUT"
eq "linux: exit code forwarded" 7 "$RC"
linux "systemd-inhibit" a "b c"
eq "linux: a refused systemd-inhibit does not stop the agent" "STUB:a b c" "$OUT"
contains "linux: gnome-session-inhibit is used instead" "gnome-session-inhibit" "$(cat "$tmp/inhibit.log")"
linux "systemd-inhibit gnome-session-inhibit" a "b c"
contains "linux: the agent still runs when every inhibitor is refused" "STUB:a b c" "$OUT"
contains "linux: and the user is warned" "sleep will NOT be blocked" "$OUT"
eq "linux: exit code forwarded without an inhibitor" 7 "$RC"

# --- summary ----------------------------------------------------------------
printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
