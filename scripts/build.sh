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

mkdir -p "$TOOLS"
# Only the download tool and the activation tool. The DRM removal tool is not built.
for tool in acsmdownloader adept_activate; do
    clang++ -O2 -std=c++17 -w \
        -I"$GOUROU/include" -I"$GOUROU/lib/updfparser/include" \
        -I"$OPENSSL/include" -I"$PUGIXML/include" -I"$LIBZIP/include" \
        "$GOUROU"/src/*.cpp "$GOUROU"/lib/updfparser/src/*.cpp \
        "$GOUROU/utils/drmprocessorclientimpl.cpp" "$GOUROU/utils/utils_common.cpp" \
        "$GOUROU/utils/$tool.cpp" \
        "$OPENSSL/lib/libcrypto.a" "$PUGIXML/lib/libpugixml.a" \
        -L"$LIBZIP/lib" -lzip -lz -lcurl \
        -o "$TOOLS/$tool"
done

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
    plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
fi
if [ -n "${MIN_MACOS:-}" ]; then
    plutil -replace LSMinimumSystemVersion -string "$MIN_MACOS" "$APP/Contents/Info.plist"
fi
cp "$TOOLS/acsmdownloader" "$TOOLS/adept_activate" "$APP/Contents/Helpers/"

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
for tool in acsmdownloader adept_activate; do
    copy_deps "$APP/Contents/Helpers/$tool"
done

# Ad-hoc signature. Apple silicon refuses changed binaries without one.
codesign --force -s - "$FW"/*.dylib "$APP/Contents/Helpers"/* 2>/dev/null
codesign --force -s - "$APP"

echo "Built: $APP"
