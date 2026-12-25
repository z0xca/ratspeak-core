#!/usr/bin/env bash
# Builds one of Ratspeak Core's iOS Rust libraries from an Xcode build
# phase (src-tauri/gen/apple/project.yml), as Android's build-android-libs.sh
# does: `app`, the window's library (libapp.a), or `host`, the host the packet
# tunnel links (libratspeak_host_ios.a). Reads PLATFORM_NAME, CONFIGURATION
# and SRCROOT from Xcode; CARGO_TARGET_DIR from the caller (default target/).
#   build-rust.sh app|host
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
what=${1:?usage: build-rust.sh app|host}

case "${PLATFORM_NAME:?run from an Xcode build phase}" in
    iphoneos) triple=aarch64-apple-ios ;;
    iphonesimulator) triple=aarch64-apple-ios-sim ;;
    *) echo "unsupported platform: $PLATFORM_NAME" >&2; exit 2 ;;
esac
profile=debug
flags=()
profile_env=()
if [[ "${CONFIGURATION:?}" == release ]]; then
    profile=release
    flags=(--release)
    # What a store build ships: one optimized unit per library.
    profile_env=(CARGO_PROFILE_RELEASE_LTO=true CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1)
fi
target_dir=${CARGO_TARGET_DIR:-$repo/target}
case "$target_dir" in /*) ;; *) target_dir="$repo/$target_dir" ;; esac
out="${SRCROOT:?}/Externals/arm64/$CONFIGURATION"

# Xcode's environment (SDKROOT above all) would point every compiler at iOS,
# build scripts included, so cargo runs in a clean one.
# The cargo the caller runs (rustup's, Homebrew's, a CI image's), kept on the clean PATH.
cargo_dir=$(dirname "$(command -v cargo || echo "${CARGO_HOME:-$HOME/.cargo}/bin/cargo")")
cargo_env=(
    HOME="$HOME"
    PATH="$cargo_dir:${CARGO_HOME:-$HOME/.cargo}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    TMPDIR="${TMPDIR:-/tmp}"
    CARGO_TARGET_DIR="$target_dir"
    IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"
)
for name in USER DEVELOPER_DIR CARGO_HOME RUSTUP_HOME RUSTUP_TOOLCHAIN RATSPEAK_DISPLAY_VERSION; do
    if [[ -n "${!name:-}" ]]; then cargo_env+=("$name=${!name}"); fi
done

case "$what" in
    app)
        # Built with custom-protocol, as the Tauri CLI builds it, so the window
        # serves its bundled pages and never a dev server.
        env -i "${cargo_env[@]}" ${profile_env[@]+"${profile_env[@]}"} cargo build --locked \
            --manifest-path "$repo/src-tauri/Cargo.toml" --lib --target "$triple" \
            --features tauri/custom-protocol ${flags[@]+"${flags[@]}"}
        built="$target_dir/$triple/$profile/libratspeak_core_lib.a"
        name=libapp.a
        ;;
    host)
        env -i "${cargo_env[@]}" ${profile_env[@]+"${profile_env[@]}"} cargo build --locked \
            --manifest-path "$repo/Cargo.toml" -p ratspeak-host-ios --target "$triple" \
            ${flags[@]+"${flags[@]}"}
        built="$target_dir/$triple/$profile/libratspeak_host_ios.a"
        name=libratspeak_host_ios.a
        ;;
    *) echo "unknown library: $what" >&2; exit 2 ;;
esac
mkdir -p "$out"
cp "$built" "$out/$name"

# The notices `tauri ios build` would bundle, from tauri.conf.json: the project's assets folder.
if [[ "$what" == app ]]; then
    /usr/bin/python3 "$repo/scripts/release/stage-bundle-resources.py" "$repo" ios "$SRCROOT/assets"
fi
