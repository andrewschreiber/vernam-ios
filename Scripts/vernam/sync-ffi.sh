#!/usr/bin/env bash
# VERNAM: copies the vernam-ffi xcframework and its generated Swift bindings into VernamKit/.
#
#   Scripts/vernam/sync-ffi.sh            # copy what the last build-ios.sh produced
#   Scripts/vernam/sync-ffi.sh --build    # run build-ios.sh first (through heavy.sh)
#
# VERNAM_DIR defaults to ~/git/vernam. The xcframework is gitignored; the Swift file is committed,
# so commit VernamKit/Sources/VernamFfi/VernamFfi.swift when it changes.
set -euo pipefail

FORK="$(cd "$(dirname "$0")/../.." && pwd)"
VERNAM_DIR="${VERNAM_DIR:-$HOME/git/vernam}"
FFI="$VERNAM_DIR/crates/vernam-ffi"

if [ "${1:-}" = "--build" ]; then
  "$VERNAM_DIR/scripts/heavy.sh" "$FFI/scripts/build-ios.sh"
fi

src_xcf="$FFI/bindings/ios/VernamFfi.xcframework"
src_swift="$FFI/bindings/swift/VernamFfi.swift"
[ -d "$src_xcf" ] || { echo "missing $src_xcf: run with --build" >&2; exit 1; }
[ -f "$src_swift" ] || { echo "missing $src_swift" >&2; exit 1; }

rm -rf "$FORK/VernamKit/VernamFfiFFI.xcframework"
cp -R "$src_xcf" "$FORK/VernamKit/VernamFfiFFI.xcframework"
mkdir -p "$FORK/VernamKit/Sources/VernamFfi"
cp "$src_swift" "$FORK/VernamKit/Sources/VernamFfi/VernamFfi.swift"
echo "synced from $VERNAM_DIR ($(git -C "$VERNAM_DIR" rev-parse --short HEAD))"
