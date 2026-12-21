#!/bin/sh
# Builds tern-avdpad-bridge (the emulator screen bridge service) and installs it into the plugin data directory:
#   <data>/bin/tern-avdpad-bridge           the executable the plugin runs
#   <data>/bin/tern-avdpad-bridge.version   the version of the crate it was built from
#
# Usage: scripts/build.sh [DATA_DIR]
# DATA_DIR defaults to $TERN_PLUGIN_DATA (set when the plugin runs this script itself), otherwise to Tern's
# plugin-data directory on this platform. native/ is first copied to <data>/src/native and built there:
# as soon as Tern sees any change in a plugin directory it reloads all plugins, so build output must
# never be written into the plugin directory.
set -eu

here=$(cd "$(dirname "$0")/.." && pwd)
id=tern-avdpad
bin=tern-avdpad-bridge

data=${1:-${TERN_PLUGIN_DATA:-}}
if [ -z "$data" ]; then
	if [ -n "${TERN_CONFIG_DIR:-}" ]; then
		data="$TERN_CONFIG_DIR/plugin-data/$id"
	elif [ "$(uname -s)" = Darwin ]; then
		data="$HOME/Library/Application Support/Tern/plugin-data/$id"
	else
		data="${XDG_STATE_HOME:-$HOME/.local/state}/tern/plugin-data/$id"
	fi
fi

# Tern's daemon may not have the login shell's PATH.
PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export PATH
if ! command -v cargo >/dev/null 2>&1; then
	echo "cargo not found: install the Rust toolchain from https://rustup.rs and build again" >&2
	exit 127
fi
if [ ! -f "$here/native/Cargo.toml" ]; then
	echo "Missing $here/native/Cargo.toml: the plugin files are incomplete, cannot build $bin" >&2
	exit 1
fi

# Sync the source to the data directory, keeping its target/ for incremental builds (tar keeps
# modification times, so unchanged files do not trigger a rebuild).
src="$data/src/native"
if ! mkdir -p "$src"; then
	echo "Cannot create the build directory $src: check write permissions on the data directory" >&2
	exit 1
fi
find "$src" -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf {} +
(cd "$here/native" && tar -cf - --exclude ./target .) | (cd "$src" && tar -xf -)

export CARGO_TARGET_DIR="$data/target"
if ! messages=$(cargo build --release --locked --quiet --message-format=json-render-diagnostics \
	--manifest-path "$src/Cargo.toml"); then
	echo "Failed to build $bin: see the cargo output above" >&2
	exit 1
fi

# Some cargo distributions ignore CARGO_TARGET_DIR, so take the artifact path from the build messages
# instead of guessing the directory.
exe=$(printf '%s\n' "$messages" | grep '"kind":\["bin"\]' | sed -n 's/.*"executable":"\([^"]*\)".*/\1/p' | tail -n 1)
if [ -z "$exe" ] || [ ! -f "$exe" ]; then
	echo "Failed to build $bin: cargo produced no executable" >&2
	exit 1
fi

mkdir -p "$data/bin"
cp "$exe" "$data/bin/$bin.tmp"
mv -f "$data/bin/$bin.tmp" "$data/bin/$bin"
sed -n 's/^version = "\(.*\)"$/\1/p' "$here/native/Cargo.toml" | head -n 1 >"$data/bin/$bin.version"
echo "$data/bin/$bin"
