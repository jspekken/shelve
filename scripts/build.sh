#!/bin/bash
# Builds "Shelve.app" into ./build.
# Needs: Xcode command line tools, and the Homebrew packages openssl, libzip, pugixml.
set -euo pipefail

# The versions of the dependencies that this app was tested with.
LIBGOUROU_COMMIT="e331b86b10587cc9a990ae9a155bd1619a5ee1a5"
UPDFPARSER_COMMIT="6060d123441a06df699eb275ae5ffdd50409b8f3"

for package in openssl libzip pugixml; do
    if ! brew --prefix --installed "$package" >/dev/null 2>&1; then
        echo "Missing Homebrew package: $package. Run: brew install openssl libzip pugixml" >&2
        exit 1
    fi
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GOUROU="$ROOT/vendor/libgourou"
OUT="$ROOT/build"
APP="$OUT/Shelve.app"
TOOLS="$OUT/tools"

OPENSSL="$(brew --prefix openssl)"
PUGIXML="$(brew --prefix pugixml)"
LIBZIP="$(brew --prefix libzip)"

# --- 1. libgourou tools -------------------------------------------------------
if [ ! -d "$GOUROU" ]; then
    git clone https://forge.soutade.fr/soutade/libgourou.git "$GOUROU"
    git -C "$GOUROU" checkout --quiet "$LIBGOUROU_COMMIT"
fi
if [ ! -d "$GOUROU/lib/updfparser" ]; then
    git clone https://forge.soutade.fr/soutade/uPDFParser.git "$GOUROU/lib/updfparser"
    git -C "$GOUROU/lib/updfparser" checkout --quiet "$UPDFPARSER_COMMIT"
fi

# Apply our small changes to build copies only: the export of the signed loan
# data, a time limit for a server that does not answer, the ByteBooks keys, and
# the place of the OpenSSL module in the app.
PATCHED="$OUT/loan-export"
OBJECTS="$PATCHED/objects"
rm -rf "$OBJECTS"
mkdir -p "$TOOLS" "$OBJECTS" "$PATCHED/include" "$PATCHED/src" "$PATCHED/utils"
cp "$GOUROU"/include/*.h "$PATCHED/include/"
cp "$GOUROU"/src/*.cpp "$PATCHED/src/"
for tool in acsmdownloader adept_activate adept_loan_mgt drmprocessorclientimpl; do
    cp "$GOUROU/utils/$tool.cpp" "$PATCHED/utils/"
done
for change in loan-export network-timeout bytebooks openssl-module; do
    patch -s -d "$PATCHED" -p0 < "$ROOT/tools/$change.patch"
done

clang++ -std=c++17 -I"$ROOT/tools" -I"$PUGIXML/include" "$ROOT/Tests/loan_export.cpp" \
    "$PUGIXML/lib/libpugixml.a" -o "$PATCHED/test-export"
"$PATCHED/test-export"

FLAGS=(-O2 -std=c++17 -w
    -I"$PATCHED/include" -I"$PATCHED/utils" -I"$ROOT/tools" -I"$GOUROU/lib/updfparser/include" -I"$GOUROU/utils"
    -I"$OPENSSL/include" -I"$PUGIXML/include" -I"$LIBZIP/include")
# All tools use the same library code, so compile it one time.
printf '%s\0' "$PATCHED"/src/*.cpp "$GOUROU"/lib/updfparser/src/*.cpp \
    "$PATCHED/utils/drmprocessorclientimpl.cpp" "$GOUROU/utils/utils_common.cpp" |
    (cd "$OBJECTS" && xargs -0 -n 1 -P 4 clang++ "${FLAGS[@]}" -c)

build_tool() {
    # $1 = output file, $2 = source file with main()
    clang++ "${FLAGS[@]}" "$2" "$OBJECTS"/*.o \
        "$OPENSSL/lib/libcrypto.a" "$PUGIXML/lib/libpugixml.a" \
        -L"$LIBZIP/lib" -lzip -lz -lcurl \
        -o "$1"
}
# The tools against a stand-in for the servers. This needs no network and no account.
build_tool "$PATCHED/test-bytebooks" "$ROOT/Tests/bytebooks.cpp"
"$PATCHED/test-bytebooks"

# Three libgourou tools: download, activation, and loans.
# The DRM removal tool of libgourou is not built.
HELPERS="acsmdownloader adept_activate adept_loan_mgt authorize_reader"
for tool in acsmdownloader adept_activate adept_loan_mgt; do
    build_tool "$TOOLS/$tool" "$PATCHED/utils/$tool.cpp"
done
# The tool of this project that authorizes an e-reader.
build_tool "$TOOLS/authorize_reader" "$ROOT/tools/authorize_reader.cpp"

# --- 2. Swift app -------------------------------------------------------------
cd "$ROOT"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/Shelve"

# --- 3. App bundle ------------------------------------------------------------
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$BIN" "$APP/Contents/MacOS/Shelve"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
# Optional overrides, used by the release workflow.
if [ -n "${VERSION:-}" ]; then
    plutil -replace CFBundleShortVersionString -string "${VERSION%%-*}" "$APP/Contents/Info.plist"
    # The full version, for the update check and the problem report.
    plutil -replace ShelveVersion -string "$VERSION" "$APP/Contents/Info.plist"
fi
if [ -n "${MIN_MACOS:-}" ]; then
    plutil -replace LSMinimumSystemVersion -string "$MIN_MACOS" "$APP/Contents/Info.plist"
fi
for tool in $HELPERS; do cp "$TOOLS/$tool" "$APP/Contents/Helpers/"; done

# Copy libzip and its Homebrew dependencies into the bundle, so that a
# Homebrew upgrade does not break the app.
FW="$APP/Contents/Frameworks"
copy_deps() {
    local file="$1"
    local deps dep
    deps="$(otool -L "$file" | awk 'NR>1 {print $1}' | grep '^/opt/homebrew' || true)"
    for dep in $deps; do
        local name
        name="$(basename "$dep")"
        if [ ! -f "$FW/$name" ]; then
            cp "$dep" "$FW/$name"
            chmod u+w "$FW/$name"
            install_name_tool -id "@rpath/$name" "$FW/$name" 2>/dev/null
            copy_deps "$FW/$name"
        fi
        install_name_tool -change "$dep" "@executable_path/../Frameworks/$name" "$file" 2>/dev/null
    done
}
for tool in $HELPERS; do
    copy_deps "$APP/Contents/Helpers/$tool"
done
# OpenSSL loads this module when a tool starts, so otool does not show it. The
# keys of Adobe use old encryption that is only in this module.
cp "$OPENSSL/lib/ossl-modules/legacy.dylib" "$FW/legacy.dylib"
chmod u+w "$FW/legacy.dylib"
install_name_tool -id "@rpath/legacy.dylib" "$FW/legacy.dylib" 2>/dev/null
copy_deps "$FW/legacy.dylib"

# Ad-hoc signature. Apple silicon refuses changed binaries without one.
codesign --force -s - "$FW"/*.dylib "$APP/Contents/Helpers"/* 2>/dev/null
codesign --force -s - "$APP"

# Start each tool as on a Mac without Homebrew. With an empty registration, a
# tool gives an error about that, but only after OpenSSL started.
CHECK="$(mktemp -d)"
trap 'rm -rf "$CHECK"' EXIT
touch "$CHECK/activation.xml" "$CHECK/devicesalt" "$CHECK/book.acsm"
echo "<deviceInfo><deviceClass>a</deviceClass><deviceType>a</deviceType><fingerprint>a</fingerprint></deviceInfo>" > "$CHECK/device.xml"
start_tool() {
    local output
    output="$(sandbox-exec -p '(version 1)(allow default)(deny file-read* (subpath "/opt/homebrew"))(deny network*)' \
        "$APP/Contents/Helpers/$1" "${@:3}" 2>&1 || true)"
    if [[ "$output" != *"$2"* ]]; then
        printf '%s does not start on a Mac without Homebrew:\n%s\n' "$1" "$output" >&2
        exit 1
    fi
}
start_tool acsmdownloader "Invalid" -D "$CHECK" -O "$CHECK" "$CHECK/book.acsm"
start_tool adept_loan_mgt "Invalid" -D "$CHECK" -l
start_tool authorize_reader "Invalid" -D "$CHECK" -r "$CHECK" -n
start_tool adept_activate "Couldn't resolve host" -a -r -O "$CHECK/new"

echo "Built: $APP"
