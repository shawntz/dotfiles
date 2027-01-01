#!/bin/bash
# Exercises linux/install without cloning from GitHub or touching the real home.
# shellcheck shell=bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALL="$ROOT/linux/install"
SUITE="$(mktemp -d "${TMPDIR:-/tmp}/shawn-linux-install.XXXXXX")"
trap 'rm -rf "$SUITE"' EXIT

fail() {
    echo "fail: $*" >&2
    exit 1
}

# A git that records its arguments and builds a tiny checkout.
mkdir -p "$SUITE/bin"
cat >"$SUITE/bin/git" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"${GIT_LOG:?}"
[[ "$1" == "clone" ]] || exit 1
dest="${*: -1}"
mkdir -p "$dest/linux" "$dest/installer/config"
printf '#!/bin/sh\necho fake\n' >"$dest/linux/shawn"
chmod +x "$dest/linux/shawn"
touch "$dest/installer/config/cli.yaml"
EOF
chmod +x "$SUITE/bin/git"

# From this checkout: link the real script, and say so when PATH lacks ~/.local/bin.
home="$SUITE/home1"
mkdir -p "$home"
out="$(HOME="$home" PATH="/usr/bin:/bin" bash "$INSTALL")"
[[ "$(readlink "$home/.local/bin/shawn")" == "$ROOT/linux/shawn" ]] || fail "link target: $out"
[[ "$out" == *"$home/.local/bin/shawn -> $ROOT/linux/shawn"* ]] || fail "missing link line: $out"
[[ "$out" == *"not on PATH"* ]] || fail "missing PATH note: $out"
[[ -x "$home/.local/bin/shawn" ]] || fail "link is not executable"

# Second run, with the directory already on PATH, stays quiet about PATH.
out="$(HOME="$home" PATH="/usr/bin:$home/.local/bin:/bin" bash "$INSTALL")"
[[ "$out" != *"not on PATH"* ]] || fail "PATH note on the second run: $out"
[[ "$(readlink "$home/.local/bin/shawn")" == "$ROOT/linux/shawn" ]] || fail "second link"

# A regular file is left in place.
home="$SUITE/home2"
mkdir -p "$home/.local/bin"
echo "keep me" >"$home/.local/bin/shawn"
if HOME="$home" PATH="/usr/bin:/bin" bash "$INSTALL" >"$SUITE/keep.out" 2>"$SUITE/keep.err"; then
    fail "replaced a regular file"
fi
[[ "$(cat "$home/.local/bin/shawn")" == "keep me" ]] || fail "regular file was changed"
[[ "$(cat "$SUITE/keep.err")" == *"not a symlink"* ]] || fail "expected symlink error"

# Piped, with no checkout yet: clone into ~/Developer/dotfiles and link that copy.
home="$SUITE/home3"
export GIT_LOG="$SUITE/git.log"
: >"$GIT_LOG"
out="$(
    HOME="$home" PATH="$SUITE/bin:/usr/bin:/bin" SHAWN_REPO_URL="https://example.invalid/dotfiles.git" \
        bash <"$INSTALL"
)"
[[ "$(cat "$GIT_LOG")" == *"clone --depth=1 https://example.invalid/dotfiles.git $home/Developer/dotfiles"* ]] || fail "clone args: $(cat "$GIT_LOG")"
expected="$(cd "$home/Developer/dotfiles" && pwd -P)/linux/shawn"
[[ "$(readlink "$home/.local/bin/shawn")" == "$expected" ]] || fail "cloned link: $(readlink "$home/.local/bin/shawn")"

# Piped again: the checkout is already there, so git is not called.
: >"$GIT_LOG"
HOME="$home" PATH="/usr/bin:/bin" bash <"$INSTALL" >/dev/null
[[ ! -s "$GIT_LOG" ]] || fail "cloned again: $(cat "$GIT_LOG")"

# Piped onto a directory that is not a checkout.
home="$SUITE/home4"
mkdir -p "$home/Developer/dotfiles"
if HOME="$home" PATH="$SUITE/bin:/usr/bin:/bin" bash <"$INSTALL" >"$SUITE/bad.out" 2>"$SUITE/bad.err"; then
    fail "used a directory that is not a checkout"
fi
[[ "$(cat "$SUITE/bad.err")" == *"not a dotfiles checkout"* ]] || fail "expected checkout error: $(cat "$SUITE/bad.err")"

# Piped with no git on PATH, and nothing cloned yet. /usr/bin is left out
# because that is where git lives on this Mac.
home="$SUITE/home5"
if HOME="$home" PATH="/bin" bash <"$INSTALL" >"$SUITE/nogit.out" 2>"$SUITE/nogit.err"; then
    fail "cloned without git"
fi
[[ "$(cat "$SUITE/nogit.err")" == *"git is not installed"* ]] || fail "expected git error: $(cat "$SUITE/nogit.err")"

echo "ok"
