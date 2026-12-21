#!/bin/sh
# tern-avdpad unified checks. Each check is enabled by the files actually present in the repository, and any
# failure gives a non-zero exit code.
#   Luau : luau-lsp strict type check + lint (with tern.d.luau and .luaurc); runs tests when tests/run.py exists
#   Rust : for each Cargo.toml runs fmt --check, clippy (-D warnings, lints in .cargo/config.toml), test
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

fail=0
step() { printf '\n== %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing $1: $2" >&2; exit 2; }; }
prune='-path ./.git -o -path ./target -o -path ./node_modules'

# ---------- Luau ----------
if [ -n "$(find . \( $prune \) -prune -o -name '*.luau' ! -name 'tern.d.luau' -print | head -n 1)" ]; then
	need tern "install Tern and make sure the tern CLI is on PATH"
	need luau-lsp "download from https://github.com/JohnnyMorganz/luau-lsp/releases and put it on PATH"

	# Only overwrite tern.d.luau when the content changed: during link development any write triggers a reload of all plugins
	step "tern.d.luau"
	tmp=$(mktemp -d)
	tern plugin types "$tmp" >/dev/null
	if cmp -s "$tmp/tern.d.luau" tern.d.luau 2>/dev/null; then
		echo "up to date"
	else
		cp "$tmp/tern.d.luau" tern.d.luau
		echo "updated"
	fi
	rm -rf "$tmp"

	step "luau-lsp analyze"
	# Tern 1.0.1's generated definitions use `declare extern type ... with`; the new solver rejects them.
	find . \( $prune \) -prune -o -name '*.luau' ! -name 'tern.d.luau' -print0 |
		xargs -0 luau-lsp analyze --platform=standard --flag:LuauSolverV2=false --definitions=@tern=tern.d.luau || fail=1
fi

if [ -f tests/run.py ]; then
	need luau "brew install luau"
	step "Luau tests (tests/run.py)"
	python3 tests/run.py || fail=1
fi

# ---------- Rust ----------
# Build in a mirror outside the plugin directory: the local cargo (huacnlee/cargo fork) ignores target-dir
# and always writes ./target, and any write inside the plugin directory makes Tern reload all plugins.
# The mirror carries .cargo/config.toml and clippy.toml so the lint rules stay the same; cargo looks up
# config from the cwd, so every command runs inside the mirror directory.
manifests=$(find . \( $prune \) -prune -o -name Cargo.toml -print)
mirror=/tmp/tern-avdpad-cargo-target
if [ -n "$manifests" ]; then
	need cargo "install rustup"
	need rsync "included with macOS"
	mkdir -p "$mirror/.cargo"
	cp .cargo/config.toml "$mirror/.cargo/config.toml"
	cp clippy.toml "$mirror/clippy.toml"
fi
for m in $manifests; do
	d=$(dirname "$m")
	mkdir -p "$mirror/$d"
	rsync -a --delete --exclude target "$d/" "$mirror/$d/"
	step "cargo fmt --check ($m)"
	(cd "$mirror/$d" && cargo fmt --check) || fail=1
	step "cargo clippy ($m)"
	(cd "$mirror/$d" && cargo clippy --all-targets -- -D warnings) || fail=1
	step "cargo test ($m)"
	(cd "$mirror/$d" && cargo test) || fail=1
	if [ -d "$d/target" ]; then
		echo "$d/target appeared inside the plugin directory (it triggers a Tern reload): delete it and build in $mirror instead" >&2
		fail=1
	fi
done

if [ "$fail" -ne 0 ]; then
	printf '\nChecks failed\n' >&2
	exit 1
fi
printf '\nAll checks passed\n'
