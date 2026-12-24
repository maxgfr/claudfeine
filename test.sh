#!/bin/sh
# test.sh — hermetic smoke tests for the claudfeine core script.
#
# No real claude/codex/caffeinate is needed: we stub the agent and the OS
# inhibitor on PATH, so these run identically on macOS, Linux and CI.

set -eu

# The tests write rc files: never follow the developer's own locations. Nor their
# settings, which the README suggests to export in every shell.
unset ZDOTDIR XDG_CONFIG_HOME FEINE_TARGET FEINE_SHELL FEINE_DISPLAY_SLEEP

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

run env PATH="$mac:$bin:/usr/bin:/bin" INHIBIT_LOG="$tmp/screen.log" FEINE_DISPLAY_SLEEP=1 "$SCRIPT" foo
eq "screen: FEINE_DISPLAY_SLEEP=1 still runs the agent" "STUB:[foo]" "$OUT"
contains "screen: caffeinate lets the display sleep" "caffeinate -ims claude foo" "$(cat "$tmp/screen.log")"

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
eq "install-alias: succeeds next to a claude() function" 0 "$RC"
contains "install-alias: still adds the other alias" "alias codex='codexfeine'" "$(cat "$home3/.bashrc")"
eq "install-alias: leaves a claude() function alone" 0 "$(grep -c 'alias claude=' "$home3/.bashrc" || true)"

# defines <desc> <shell> <startup file>: the file gives claude a meaning
defn=0
defines() {
  defn=$((defn + 1))
  h="$tmp/def$defn"
  mkdir -p "$h/.config/fish"
  case "$2" in
    fish) f="$h/.config/fish/config.fish" ;;
    *) f="$h/.${2}rc" ;;
  esac
  printf '%s\n' "$3" >"$f"
  run env PATH="$bin:/usr/bin:/bin" HOME="$h" FEINE_SHELL="$2" "$SCRIPT" --feine-install-alias
  lacks "install-alias: keeps $1" "alias claude='claudfeine'" "$(cat "$f")"
  contains "install-alias: says so for $1" "'claude' already has an alias or a function" "$OUT"
}
defines "the second alias of a line" bash "alias ll=ls claude='echo mine'"
defines "an alias after another command" bash "true && alias claude=mine"
defines "an alias on a continued line" bash "alias ll=ls \\
  claude=mine"
defines "an alias whose name is quoted" bash "alias 'claude=echo mine'"
defines "an alias after a quoted #" bash "alias hash='echo # x' claude=mine"
defines "an alias behind an option" zsh "alias -g claude=mine"
defines "a function with spaces in its parentheses" bash "claude( ) { echo mine; }"
defines "a function with its parentheses apart" bash "  claude (  ) { echo mine; }"
defines "a function defined in a condition" bash "if true; then claude() { echo mine; }; fi"
defines "a zsh function among several names" zsh "function other claude { echo mine; }"
defines "an alias after a text with an apostrophe" bash "cat <<END
don't
END
alias claude=mine"
defines "a fish alias behind an option" fish "alias --save claude 'mine'"

# what the startup file reads counts too
home5="$tmp/home5"
mkdir -p "$home5/.config/fish/functions"
printf "if [ -f ~/.bash_aliases ]; then\n  . ~/.bash_aliases\nfi\n" >"$home5/.bashrc"
printf "alias claude=mine\n" >"$home5/.bash_aliases"
run env PATH="$bin:/usr/bin:/bin" HOME="$home5" FEINE_SHELL=bash "$SCRIPT" --feine-install-alias
lacks "install-alias: keeps an alias of a sourced file" "alias claude=" "$(cat "$home5/.bashrc")"
contains "install-alias: names the sourced file" ".bash_aliases" "$OUT"
printf "function claude\nend\n" >"$home5/.config/fish/functions/claude.fish"
run env PATH="$bin:/usr/bin:/bin" HOME="$home5" FEINE_SHELL=fish "$SCRIPT" --feine-install-alias
lacks "install-alias: keeps an autoloaded fish function" "alias claude=" "$(cat "$home5/.config/fish/config.fish")"

# what only looks like a definition does not count
home6="$tmp/home6"
mkdir -p "$home6"
cat >"$home6/.bashrc" <<'EOF'
# alias claude=old
alias cc='claude --continue' # claude() was here
alias claudex=x my-claude=y
export CLAUDE=1
claude --version >/dev/null 2>&1
other() { claude "$@"; }
EOF
cp "$home6/.bashrc" "$home6/before"
run env PATH="$bin:/usr/bin:/bin" HOME="$home6" FEINE_SHELL=bash "$SCRIPT" --feine-install-alias
contains "install-alias: comments and mentions are not definitions" "alias claude='claudfeine'" "$(cat "$home6/.bashrc")"

# bash itself, on the report's own example: both meanings stay
if command -v bash >/dev/null 2>&1; then
  printf "alias ll=ls claude='echo mine'\ncodex( ) { echo custom; }\n" >"$home6/.bashrc"
  run env PATH="$bin:/usr/bin:/bin" HOME="$home6" FEINE_SHELL=bash "$SCRIPT" --feine-install-alias
  OUT=$(HOME="$home6" bash --norc -c 'shopt -s expand_aliases; . ~/.bashrc; alias claude; type codex; alias codex' 2>&1) || true
  contains "install-alias: bash still sees the user's alias" "alias claude='echo mine'" "$OUT"
  contains "install-alias: bash still sees the user's function" "echo custom" "$OUT"
  lacks "install-alias: bash sees no wrapper" "codexfeine" "$OUT"
fi

# the printed command works as it is, spaces and quotes included
mkdir -p "$tmp/space d'ir"
run env PATH="$bin:/usr/bin:/bin" HOME="$home6" ZDOTDIR="$tmp/space d'ir" FEINE_SHELL=zsh "$SCRIPT" --feine-install-alias
activate=$(printf '%s\n' "$OUT" | sed -n 's/.*restart your shell or run  \(.*\)  to activate.*/\1/p')
run env PATH="$bin:/usr/bin:/bin" sh -c "$activate && alias claude"
contains "install-alias: the printed command activates the aliases" "claudfeine" "$OUT"
eq "install-alias: the printed command succeeds" 0 "$RC"

# --- 8. uninstall-alias: the rc file is back to what it was -----------------
home4="$tmp/home4"
mkdir -p "$home4/dotfiles"
printf "export A=1\n\nalias ll='ls -l'\n\n" >"$home4/dotfiles/zshrc"
cp "$home4/dotfiles/zshrc" "$home4/before"
ln -s dotfiles/zshrc "$home4/.zshrc"
feine4() { run env PATH="$bin:/usr/bin:/bin" HOME="$home4" ZDOTDIR='' FEINE_SHELL=zsh "$SCRIPT" "$@"; }
feine4 --feine-install-alias
eq "uninstall-alias: the aliases are there first" 2 "$(grep -c "^alias c[lo].*feine'" "$home4/.zshrc")"
if [ -L "$home4/.zshrc" ]; then link=yes; else link=no; fi
eq "install-alias: keeps a symlinked rc file a symlink" yes "$link"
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
contains "uninstall-alias: and mentions it" "alias claude='claudfeine'" "$OUT"

# only what was installed goes, wherever it is now
mkdir -p "$tmp/one" "$tmp/home7"
for tool in claude caffeinate claudfeine; do cp -P "$bin/$tool" "$tmp/one/$tool"; done
feine7() { run env PATH="$1:/usr/bin:/bin" HOME="$tmp/home7" FEINE_SHELL=bash "$SCRIPT" "$2"; }
echo "export A=1" >"$tmp/home7/.bashrc"
chmod 640 "$tmp/home7/.bashrc"
feine7 "$tmp/one" --feine-install-alias
lacks "install-alias: skips the wrapper that is not on PATH" "codex" "$(cat "$tmp/home7/.bashrc")"
echo "alias codex='codexfeine'" >>"$tmp/home7/.bashrc"
feine7 "$bin" --feine-uninstall-alias
eq "uninstall-alias: leaves the alias added by hand after ours" "export A=1
alias codex='codexfeine'" "$(cat "$tmp/home7/.bashrc")"
eq "uninstall-alias: keeps the file mode" "$tmp/home7/.bashrc" "$(find "$tmp/home7/.bashrc" -perm 640)"
contains "uninstall-alias: tells how to drop the one it removed" "unalias claude" "$OUT"
lacks "uninstall-alias: and only that one" "unalias claude codex" "$OUT"

echo "export A=1" >"$tmp/home7/.bashrc"
feine7 "$bin" --feine-install-alias
awk '/^alias codex/ { print "# my note" } { print }' "$tmp/home7/.bashrc" >"$tmp/noted"
cp "$tmp/noted" "$tmp/home7/.bashrc"
feine7 "$bin" --feine-uninstall-alias
eq "uninstall-alias: removes both aliases around a comment, not the comment" "export A=1
# my note" "$(cat "$tmp/home7/.bashrc")"

# files written before the aliases were marked
old_header='# Added by claudfeine — run your agent caffeinated (claudfeine --feine-help).'
printf "export A=1\n\n%s\nalias claude='claudfeine'\nalias codex='codexfeine'\nexport B=2" "$old_header" >"$tmp/home7/.bashrc"
feine7 "$bin" --feine-uninstall-alias
eq "uninstall-alias: removes what an earlier version wrote" 0 "$RC"
printf "export A=1\nexport B=2" >"$tmp/expected"
if cmp -s "$tmp/expected" "$tmp/home7/.bashrc"; then same=yes; else same=no; fi
eq "uninstall-alias: and adds no newline at the end" yes "$same"
printf "%s\nalias claude='claudfeine'\n# my note\nalias codex='codexfeine'\n" "$old_header" >"$tmp/home7/.bashrc"
feine7 "$bin" --feine-uninstall-alias
eq "uninstall-alias: an alias it cannot attribute is an incomplete removal" 1 "$RC"
contains "uninstall-alias: which it names" "alias codex='codexfeine'" "$OUT"
feine7 "$bin" --feine-uninstall-alias
contains "uninstall-alias: again on the next run" "alias codex='codexfeine'" "$OUT"

# a failure leaves the startup file as it was, byte for byte
fails() { # desc action command-to-break stub-body
  mkdir -p "$tmp/broken"
  rm -f "$tmp/broken"/*
  printf '#!/bin/sh\n%s\n' "$4" >"$tmp/broken/$3"
  chmod +x "$tmp/broken/$3"
  cp "$tmp/home7/.bashrc" "$tmp/before7"
  run env PATH="$tmp/broken:$bin:/usr/bin:/bin" HOME="$tmp/home7" FEINE_SHELL=bash "$SCRIPT" "$2"
  if cmp -s "$tmp/before7" "$tmp/home7/.bashrc"; then same=yes; else same=no; fi
  eq "$1: the file is untouched" yes "$same"
  if [ "$RC" -ne 0 ]; then ok "$1: it is an error"; else no "$1: it is an error" "not 0" "$RC"; fi
  lacks "$1: no success is claimed" "removed the" "$OUT"
  lacks "$1: no activation is suggested" "to activate" "$OUT"
  eq "$1: nothing is left beside it" ".bashrc" "$(ls -A "$tmp/home7")"
}
for action in install uninstall; do
  echo "export A=1" >"$tmp/home7/.bashrc"
  [ "$action" = install ] || feine7 "$bin" --feine-install-alias
  fails "$action-alias with a failing awk" "--feine-$action-alias" awk 'exit 2'
  fails "$action-alias with a failing cp" "--feine-$action-alias" cp 'exit 1'
  fails "$action-alias with a failing mv" "--feine-$action-alias" mv 'exit 1'
  fails "$action-alias with a failing mktemp" "--feine-$action-alias" mktemp 'exit 1'
done
echo "export A=1" >"$tmp/home7/.bashrc"
feine7 "$bin" --feine-install-alias
# shellcheck disable=SC2016  # the stub's own variables
fails "uninstall-alias with a short write" --feine-uninstall-alias awk 'case "$*" in *drop=*) echo "export"; exit 0 ;; esac
exec /usr/bin/awk "$@"'
# whether cat is needed or not, all or nothing
echo "export A=1" >"$tmp/home7/.bashrc"
feine7 "$bin" --feine-install-alias
fails_not=$(cat "$tmp/home7/.bashrc")
printf '#!/bin/sh\nexit 1\n' >"$tmp/broken/cat"
rm "$tmp/broken/awk"
chmod +x "$tmp/broken/cat"
run env PATH="$tmp/broken:$bin:/usr/bin:/bin" HOME="$tmp/home7" FEINE_SHELL=bash "$SCRIPT" --feine-uninstall-alias
case "$RC:$(cat "$tmp/home7/.bashrc")" in
  "0:export A=1" | "1:$fails_not") ok "uninstall-alias with a failing cat: no content is lost" ;;
  *) no "uninstall-alias with a failing cat: no content is lost" "all or nothing" "$RC:$(cat "$tmp/home7/.bashrc")" ;;
esac
echo "a file, not a directory" >"$tmp/no-dir"
run env PATH="$bin:/usr/bin:/bin" HOME="$tmp/no-dir" FEINE_SHELL=bash "$SCRIPT" --feine-install-alias
eq "install-alias: a startup file that cannot be created is an error" 1 "$RC"
contains "install-alias: which it reports" "could not change" "$OUT"
rm "$tmp/home7/.bashrc"
feine7 "$bin" --feine-uninstall-alias
eq "uninstall-alias: no startup file, nothing to remove" 0 "$RC"
feine7 "$bin" --feine-install-alias
chmod 000 "$tmp/home7/.bashrc"
if [ -r "$tmp/home7/.bashrc" ]; then
  echo "skip - unreadable startup file: running as root"
else
  for action in install uninstall; do
    feine7 "$bin" "--feine-$action-alias"
    eq "$action-alias: an unreadable startup file is an error" 1 "$RC"
    contains "$action-alias: which says why" "cannot read" "$OUT"
  done
fi
chmod 600 "$tmp/home7/.bashrc"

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
echo "$tool $*" >"$INHIBIT_LOG.asked"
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
contains "linux: the screen is kept on" "--what=sleep:idle " "$(cat "$tmp/inhibit.log.asked")"
export FEINE_DISPLAY_SLEEP=1
linux "" a
contains "linux: FEINE_DISPLAY_SLEEP=1 lets the screen turn off" "--what=sleep " "$(cat "$tmp/inhibit.log.asked")"
linux "systemd-inhibit" a
contains "linux: with gnome-session-inhibit too" "--inhibit suspend " "$(cat "$tmp/inhibit.log.asked")"
unset FEINE_DISPLAY_SLEEP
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
