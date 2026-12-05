#!/usr/bin/env bash
#
# rebrand.sh
#
# Downloads an open-source Android TV client, rebrands it as the official app it
# replaces (name + icons + banner) using assets extracted from the real app, then
# rebuilds, signs, and installs it on a connected Android TV device.
#
# Supported apps (--app):
#   tizentube  TizenTube Cobalt (reisxd/TizenTubeCobalt)  -> "YouTube"
#   twitch     SmartTwitchTV    (fgl27/SmartTwitchTV)     -> "Twitch"
#
# Bundled in tools/:
#   - apktool.jar
#   - uber-apk-signer.jar
#
# Must be pre-installed on the system (the script offers to install missing ones
# via winget, choco, brew, apt, dnf or pacman):
#   - java  (JDK 11+)    — winget install EclipseAdoptium.Temurin.21.JDK / brew install --cask temurin
#   - adb               — winget install Google.PlatformTools / brew install android-platform-tools
#   - ImageMagick       — winget install ImageMagick.ImageMagick / brew install imagemagick
#   - curl              — built into most systems
#
# Usage:
#   ./rebrand.sh [--app tizentube|twitch] [--device-ip 192.168.0.168] [--release TAG]
#   If --release is omitted, the latest release is fetched from GitHub.
#

set -euo pipefail

# ──────────────────────────── defaults ────────────────────────────
DEVICE_IP="${DEVICE_IP:-}"
RELEASE="${RELEASE:-}"
ADB_PORT="5555"
APP="${APP:-tizentube}"
NEW_APP_NAME=""   # falls back to the profile's name unless --app-name is given
DRY_RUN=false
NO_CACHE=false
FORCE_CLEAN_INSTALL=false

# Resolve script directory for local assets and tools
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSETS_DIR="${SCRIPT_DIR}/assets"
TOOLS_DIR="${SCRIPT_DIR}/tools"
APKTOOL_JAR="${TOOLS_DIR}/apktool.jar"
UBER_SIGNER_JAR="${TOOLS_DIR}/uber-apk-signer.jar"
WORK_DIR="${SCRIPT_DIR}/build"
CACHE_DIR="${SCRIPT_DIR}/.cache"
DIST_DIR="${SCRIPT_DIR}/dist"
BACKUP_DIR="${SCRIPT_DIR}/backups"

# Dedicated signing key. Android only allows in-place updates (keeping
# settings and logins) when every build is signed with the same key, so this
# keystore is generated once and reused across runs, machines and apps.
# uber-apk-signer's default would pick up ~/.android/debug.keystore when it
# exists, which differs per machine. Keep this file safe — it's gitignored.
KEYSTORE="${KEYSTORE:-${SCRIPT_DIR}/keystore/tizentube.keystore}"
KEYSTORE_ALIAS="${KEYSTORE_ALIAS:-tizentube}"
# The password comes from $KEYSTORE_PASS, or else from a file next to the
# keystore. Both are generated together on first run; never hard-code it.
KEYSTORE_PASS_FILE="${KEYSTORE_PASS_FILE:-${KEYSTORE}.pass}"

# ──────────────────────────── parse args ──────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)       [[ -n "${2:-}" ]] || { echo "--app requires an argument"; exit 1; }; APP="$2"; shift 2 ;;
    --device-ip) [[ -n "${2:-}" ]] || { echo "--device-ip requires an argument"; exit 1; }; DEVICE_IP="$2"; shift 2 ;;
    --release)   [[ -n "${2:-}" ]] || { echo "--release requires an argument"; exit 1; }; RELEASE="$2"; shift 2 ;;
    --app-name)  [[ -n "${2:-}" ]] || { echo "--app-name requires an argument"; exit 1; }; NEW_APP_NAME="$2"; shift 2 ;;
    --dry-run)   DRY_RUN=true; shift ;;
    --no-cache)  NO_CACHE=true; shift ;;
    --clean-install) FORCE_CLEAN_INSTALL=true; shift ;;
    --help|-h)
      cat <<'USAGE'
Usage: rebrand.sh [options]

  --app tizentube|twitch   Which app to rebrand (default: tizentube)
  --device-ip IP           Connect to this Android TV over the network first
  --release TAG            Pin a release tag (default: the latest)
  --app-name NAME          Override the rebranded name
  --dry-run                Build and sign, but do not touch a device
  --no-cache               Re-download the APK even if it is already cached
  --clean-install          Uninstall first, wiping the app's data
USAGE
      exit 0 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# ──────────────────────────── helpers ─────────────────────────────
# printf '%b' rather than echo so a \n in a message renders as a line break
# whether or not colour is on -- plain echo would print it literally.
if [[ -z "${NO_COLOR:-}" ]] && [[ -t 1 ]]; then
  info()  { printf '\033[1;34m[INFO]\033[0m  %b\n' "$*"; }
  ok()    { printf '\033[1;32m[OK]\033[0m    %b\n' "$*"; }
  warn()  { printf '\033[1;33m[WARN]\033[0m  %b\n' "$*"; }
  fail()  { printf '\033[1;31m[FAIL]\033[0m  %b\n' "$*"; exit 1; }
else
  info()  { printf '[INFO]  %b\n' "$*"; }
  ok()    { printf '[OK]    %b\n' "$*"; }
  warn()  { printf '[WARN]  %b\n' "$*"; }
  fail()  { printf '[FAIL]  %b\n' "$*"; exit 1; }
fi

# Cross-platform sed -i (macOS requires backup suffix)
sedi() {
  if sed --version &>/dev/null; then
    sed -i "$@"       # GNU sed
  else
    sed -i '' "$@"    # BSD/macOS sed
  fi
}

# Extract image dimensions using ImageMagick identify
get_image_size() {
  if [[ "$MAGICK" == "magick" ]]; then
    MSYS_NO_PATHCONV=1 magick identify -format '%w %h' "$1" 2>/dev/null || true
  else
    identify -format '%w %h' "$1" 2>/dev/null || true
  fi
}

# ImageMagick 6 ships `convert`, but on Windows C:\Windows\System32\convert.exe
# (the FAT-to-NTFS disk utility) shadows it. Only accept a real ImageMagick.
have_imagemagick_convert() {
  command -v convert &>/dev/null || return 1
  convert -version </dev/null 2>&1 | grep -qi imagemagick
}

# Resize wrapper that suppresses MSYS path mangling on Windows
magick_resize() {
  MSYS_NO_PATHCONV=1 "$MAGICK" "$1" -resize "${2}x${3}!" "$4"
}

# ──────────────────────────── package manager detection ───────────
detect_pkg_manager() {
  if command -v choco &>/dev/null; then
    echo "choco"
  elif command -v winget &>/dev/null; then
    echo "winget"
  elif command -v brew &>/dev/null; then
    echo "brew"
  elif command -v apt-get &>/dev/null; then
    echo "apt"
  elif command -v dnf &>/dev/null; then
    echo "dnf"
  elif command -v pacman &>/dev/null; then
    echo "pacman"
  else
    echo ""
  fi
}

# Map a dependency name to the install command for each package manager
pkg_install_cmd() {
  local dep="$1" pm="$2"
  case "$dep" in
    java)
      case "$pm" in
        choco)  echo "choco install -y temurin" ;;
        winget) echo "winget install -e --accept-source-agreements --accept-package-agreements --id EclipseAdoptium.Temurin.21.JDK" ;;
        brew)   echo "brew install --cask temurin" ;;
        apt)    echo "sudo apt-get install -y default-jdk" ;;
        dnf)    echo "sudo dnf install -y java-17-openjdk" ;;
        pacman) echo "sudo pacman -S --noconfirm jdk-openjdk" ;;
      esac ;;
    adb)
      case "$pm" in
        choco)  echo "choco install -y scrcpy" ;;
        winget) echo "winget install -e --accept-source-agreements --accept-package-agreements --id Google.PlatformTools" ;;
        brew)   echo "brew install android-platform-tools" ;;
        apt)    echo "sudo apt-get install -y adb" ;;
        dnf)    echo "sudo dnf install -y android-tools" ;;
        pacman) echo "sudo pacman -S --noconfirm android-tools" ;;
      esac ;;
    imagemagick)
      case "$pm" in
        choco)  echo "choco install -y imagemagick" ;;
        winget) echo "winget install -e --accept-source-agreements --accept-package-agreements --id ImageMagick.ImageMagick" ;;
        brew)   echo "brew install imagemagick" ;;
        apt)    echo "sudo apt-get install -y imagemagick" ;;
        dnf)    echo "sudo dnf install -y ImageMagick" ;;
        pacman) echo "sudo pacman -S --noconfirm imagemagick" ;;
      esac ;;
    curl)
      case "$pm" in
        choco)  echo "choco install -y curl" ;;
        winget) echo "winget install -e --accept-source-agreements --accept-package-agreements --id cURL.cURL" ;;
        brew)   echo "brew install curl" ;;
        apt)    echo "sudo apt-get install -y curl" ;;
        dnf)    echo "sudo dnf install -y curl" ;;
        pacman) echo "sudo pacman -S --noconfirm curl" ;;
      esac ;;
  esac
}

# Prompt user to auto-install a missing dependency, or fail
prompt_install() {
  local dep="$1" pm="$2"
  local cmd
  cmd=$(pkg_install_cmd "$dep" "$pm")
  if [[ -z "$cmd" ]]; then
    fail "'$dep' is not installed and no supported package manager was found. Install it manually and re-run."
  fi
  warn "'$dep' is not installed."
  read -rp "       Install it now with: $cmd ? [Y/n] " answer
  answer="${answer:-y}"
  if [[ "$answer" =~ ^[Yy]$ ]]; then
    info "Running: $cmd"
    $cmd || fail "Failed to install '$dep'. Install it manually and re-run."
    ok "'$dep' installed."
  else
    fail "'$dep' is required. Install it manually and re-run."
  fi
}

# Check for a command; offer to install if missing
check_or_install() {
  local cmd_name="$1" dep_name="$2"
  if ! command -v "$cmd_name" &>/dev/null; then
    prompt_install "$dep_name" "$PKG_MANAGER"
    # Re-check after install
    command -v "$cmd_name" &>/dev/null || fail "'$cmd_name' was installed but is not on PATH in this shell. Open a new terminal and re-run this script."
  fi
}

# ──────────────────────────── app profiles ────────────────────────
# Each profile says where the app comes from, what to rename it to, and which
# files inside the decompiled APK are overwritten by which bundled asset.
# ASSET_MAP entries are "<path under the profile's assets dir>|<path in the APK>".
ASSET_MAP=()
APK_PATTERN=""

case "$APP" in
  tizentube)
    APP_REPO="reisxd/TizenTubeCobalt"
    APP_PACKAGE="io.gh.reisxd.tizentube.cobalt"
    APP_ASSETS="${ASSETS_DIR}/youtube"
    APP_LABEL="TizenTube Cobalt"
    NEEDS_ABI=true
    : "${NEW_APP_NAME:=YouTube}"
    for density in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
      ASSET_MAP+=("icons/ic_launcher_${density}.png|res/mipmap-${density}/ic_app.png")
      ASSET_MAP+=("banners/app_banner.png|res/drawable-${density}/app_banner.png")
    done
    ;;
  twitch)
    APP_REPO="fgl27/SmartTwitchTV"
    APP_PACKAGE="com.fgl27.twitch"
    APP_ASSETS="${ASSETS_DIR}/twitch"
    APP_LABEL="SmartTwitchTV"
    NEEDS_ABI=false
    APK_PATTERN="SmartTV_twitch_.*[.]apk"
    : "${NEW_APP_NAME:=Twitch}"
    ASSET_MAP=(
      "banners/app_banner.png|res/drawable-xhdpi/banner.png"
      "icons/ic_launcher.png|res/mipmap-nodpi/ic_launcher.png"
      "icons/app_icon.png|res/mipmap-nodpi/app_icon.png"
      "icons/ic_splash.png|res/mipmap-nodpi/ic_splash.png"
      "icons/ic_launcher_adaptive_back.png|res/drawable-xhdpi/ic_launcher_adaptive_back.png"
      "icons/ic_launcher_adaptive_fore.png|res/drawable-xhdpi/ic_launcher_adaptive_fore.png"
    )
    ;;
  *)
    echo "[FAIL]  Unknown --app '${APP}'. Supported: tizentube, twitch"
    exit 1 ;;
esac

# ──────────────────────────── preflight ───────────────────────────
info "App: ${APP_LABEL} (${APP_PACKAGE}) → rebranding as '${NEW_APP_NAME}'"
info "Checking prerequisites..."

PKG_MANAGER=$(detect_pkg_manager)
if [[ -n "$PKG_MANAGER" ]]; then
  info "Detected package manager: $PKG_MANAGER"
else
  info "No supported package manager detected — missing deps must be installed manually."
fi

check_or_install java java
check_or_install adb adb
check_or_install curl curl
command -v keytool &>/dev/null || fail "'keytool' not found — it ships with the JDK; make sure the JDK's bin directory is on PATH."

# Detect ImageMagick command (v7 uses magick, v6 uses convert)
if command -v magick &>/dev/null; then
  MAGICK=magick
elif have_imagemagick_convert; then
  MAGICK=convert
else
  prompt_install imagemagick "$PKG_MANAGER"
  # Re-detect after install
  if command -v magick &>/dev/null; then
    MAGICK=magick
  elif have_imagemagick_convert; then
    MAGICK=convert
  else
    fail "ImageMagick was installed but is not on PATH in this shell. Open a new terminal and re-run this script."
  fi
fi

[[ -f "$APKTOOL_JAR" ]]      || fail "apktool.jar not found at ${APKTOOL_JAR}"
[[ -f "$UBER_SIGNER_JAR" ]]  || fail "uber-apk-signer.jar not found at ${UBER_SIGNER_JAR}"
[[ -d "${APP_ASSETS}/icons" ]] || fail "Icon assets not found at ${APP_ASSETS}/icons"
ok "All prerequisites found (bundled tools + system commands)."

# ──────────────────────────── resolve release ─────────────────────
if [[ -z "$RELEASE" ]]; then
  info "No --release specified, fetching latest from GitHub..."
  RELEASE=$(curl -sL "https://api.github.com/repos/${APP_REPO}/releases/latest" \
    | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name":\s*"([^"]+)".*/\1/') \
    || true
  if [[ -z "$RELEASE" ]]; then
    fail "Could not determine latest release. Specify one with --release TAG"
  fi
  ok "Latest release: ${RELEASE}"
fi

# ──────────────────────────── connect device ──────────────────────
if [[ "$DRY_RUN" != true ]]; then
  if [[ -n "$DEVICE_IP" ]]; then
    info "Connecting to device at ${DEVICE_IP}:${ADB_PORT}..."
    ADB_CONNECT_OUT=$(adb connect "${DEVICE_IP}:${ADB_PORT}" 2>&1) || true
    if ! echo "$ADB_CONNECT_OUT" | grep -qE "connected|already"; then
      fail "Could not connect to device: ${ADB_CONNECT_OUT}\n       Check IP and that network debugging is enabled."
    fi
    ok "Connected to device."
  else
    info "No --device-ip provided, assuming device is already connected."
  fi

  # Verify device is reachable
  ADB_DEVICES_OUT=$(adb devices -l 2>&1)
  if echo "$ADB_DEVICES_OUT" | tail -n +2 | grep -q "unauthorized"; then
    fail "Device is connected but unauthorized.\n       Check the TV screen for an ADB authorization prompt and tap 'Always allow from this computer'.\n       If no prompt appears, revoke USB debugging authorizations in Developer Options and reconnect."
  elif echo "$ADB_DEVICES_OUT" | tail -n +2 | grep -q "offline"; then
    fail "Device is connected but offline. Try: adb disconnect ${DEVICE_IP}:${ADB_PORT} && adb connect ${DEVICE_IP}:${ADB_PORT}"
  elif ! echo "$ADB_DEVICES_OUT" | tail -n +2 | grep -qE '\bdevice\b'; then
    fail "No ADB device found. 'adb devices -l' output:\n${ADB_DEVICES_OUT}"
  fi
  ok "ADB device detected."
else
  info "Dry run — skipping device connection."
fi

# ──────────────────────────── resolve APK url ─────────────────────
if [[ "$NEEDS_ABI" == true ]]; then
  # This app ships one APK per ABI under a fixed filename
  if [[ "$DRY_RUN" != true ]]; then
    DEVICE_ABI=$(adb shell getprop ro.product.cpu.abilist 2>/dev/null | tr -d '\r' | cut -d',' -f1)
    case "$DEVICE_ABI" in
      arm64-v8a)  APK_VARIANT="cobalt-arm64.apk" ;;
      armeabi-v7a|armeabi) APK_VARIANT="cobalt-arm.apk" ;;
      *) fail "Unsupported device ABI: ${DEVICE_ABI:-unknown}. Available APKs: cobalt-arm64.apk, cobalt-arm.apk" ;;
    esac
    info "Detected device ABI: ${DEVICE_ABI} → ${APK_VARIANT}"
  else
    APK_VARIANT="cobalt-arm64.apk"
    info "Dry run — defaulting to ${APK_VARIANT}"
  fi
  APK_URL="https://github.com/${APP_REPO}/releases/download/${RELEASE}/${APK_VARIANT}"
else
  # One universal APK whose filename carries the version — look it up by pattern
  info "Looking up release asset matching ${APK_PATTERN}..."
  APK_URL=$(curl -sL "https://api.github.com/repos/${APP_REPO}/releases/tags/${RELEASE}" \
    | grep -oE '"browser_download_url": *"[^"]+"' \
    | sed -E 's/.*"(https[^"]+)".*/\1/' \
    | grep -E "/${APK_PATTERN}$" | head -1) || true
  [[ -n "$APK_URL" ]] || fail "No release asset matching ${APK_PATTERN} in ${APP_REPO} ${RELEASE}"
  APK_VARIANT="$(basename "$APK_URL")"
  info "Release asset: ${APK_VARIANT}"
fi

# ──────────────────────────── work dir ────────────────────────────
if [[ -d "$WORK_DIR" ]]; then
  if [[ -d "${WORK_DIR}/signed" ]]; then
    warn "Previous build found in ${WORK_DIR}/signed — it will be overwritten."
  fi
  rm -rf "$WORK_DIR"
fi
mkdir -p "$WORK_DIR"
info "Working directory: $WORK_DIR"

# ──────────────────────────── download APK ────────────────────────
# Cached per app and release tag, outside the work dir so it survives the wipe
# above -- these downloads are large and never change once a tag is published.
CACHED_APK="${CACHE_DIR}/${APP}/${RELEASE}/${APK_VARIANT}"
SOURCE_APK="${WORK_DIR}/${APK_VARIANT}"

if [[ "$NO_CACHE" != true ]] && [[ -s "$CACHED_APK" ]]; then
  info "Using cached ${APK_VARIANT} ($(du -h "$CACHED_APK" | cut -f1))."
  cp "$CACHED_APK" "$SOURCE_APK"
else
  info "Downloading ${APP_LABEL} ${RELEASE}..."
  mkdir -p "$(dirname "$CACHED_APK")"
  # Download to a temp name so an interrupted transfer never poisons the cache
  curl -L --fail -o "${CACHED_APK}.part" "$APK_URL"     || { rm -f "${CACHED_APK}.part"; fail "Failed to download ${APP_LABEL} from $APK_URL"; }
  mv "${CACHED_APK}.part" "$CACHED_APK"
  cp "$CACHED_APK" "$SOURCE_APK"
  ok "Downloaded ${APP_LABEL} ($(du -h "$SOURCE_APK" | cut -f1))."
fi

# ──────────────────────────── decompile ───────────────────────────
DECOMPILED_DIR="${WORK_DIR}/decompiled"
info "Decompiling ${APP_LABEL}..."
java -jar "$APKTOOL_JAR" d "$SOURCE_APK" -o "$DECOMPILED_DIR" -f &>/dev/null \
  || fail "apktool decompile failed"
ok "Decompiled ${APP_LABEL}."

# ──────────────────────────── change app name ─────────────────────
info "Changing app name to '${NEW_APP_NAME}'..."

# Escape special sed characters in app name
SAFE_APP_NAME=$(printf '%s' "$NEW_APP_NAME" | sed 's/[&\\|/]/\\&/g')

# strings.xml
STRINGS_FILE="${DECOMPILED_DIR}/res/values/strings.xml"
if [[ -f "$STRINGS_FILE" ]]; then
  sedi "s|<string name=\"app_name\">.*</string>|<string name=\"app_name\">${SAFE_APP_NAME}</string>|" "$STRINGS_FILE"
fi

# AndroidManifest.xml label (handle both android: and apktool 3.x n0:/n1: namespace prefixes)
MANIFEST="${DECOMPILED_DIR}/AndroidManifest.xml"
sedi -E 's|(android\|n[0-9]+):label="[^"]*"|\1:label="'"${SAFE_APP_NAME}"'"|g' "$MANIFEST"

# Fix extractNativeLibs for rebuilt APK (handle both android: and n0:/n1: prefixes)
sedi -E 's|(android\|n[0-9]+):extractNativeLibs="false"|\1:extractNativeLibs="true"|' "$MANIFEST"

ok "App name set to '${NEW_APP_NAME}'."

# ──────────────────────────── replace assets ──────────────────────
info "Replacing icons and banners from bundled assets..."

REPLACED=0
MISSING=()
for entry in "${ASSET_MAP[@]}"; do
  src="${APP_ASSETS}/${entry%%|*}"
  dst="${DECOMPILED_DIR}/${entry#*|}"
  if [[ ! -f "$src" ]]; then
    MISSING+=("${entry%%|*}")
    continue
  fi
  # apktool 3.x may strip extensions — try both foo.png and foo
  [[ -f "$dst" ]] || dst="${dst%.png}"
  [[ -f "$dst" ]] || continue   # this density/variant isn't present in the APK
  dims=$(get_image_size "$dst")
  if [[ -n "$dims" ]]; then
    w=$(echo "$dims" | cut -d' ' -f1)
    h=$(echo "$dims" | cut -d' ' -f2)
    magick_resize "$src" "$w" "$h" "$dst" \
      || fail "ImageMagick failed to resize ${src} to ${w}x${h}"
  else
    cp "$src" "$dst"
  fi
  REPLACED=$((REPLACED + 1))
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  warn "Bundled assets missing, skipped: ${MISSING[*]}"
fi
[[ "$REPLACED" -gt 0 ]] || fail "No assets were replaced — the APK layout may have changed."
ok "Replaced ${REPLACED} image(s)."

# ──────────────────────────── rebuild APK ─────────────────────────
UNSIGNED_APK="${WORK_DIR}/rebranded-unsigned.apk"
info "Rebuilding APK..."
java -jar "$APKTOOL_JAR" b "$DECOMPILED_DIR" -o "$UNSIGNED_APK" &>/dev/null \
  || fail "apktool build failed"
ok "APK rebuilt."

# ──────────────────────────── sign APK ────────────────────────────
if [[ ! -f "$KEYSTORE" ]]; then
  info "No signing keystore found — generating one at ${KEYSTORE}..."
  mkdir -p "$(dirname "$KEYSTORE")"
  if [[ -z "${KEYSTORE_PASS:-}" ]]; then
    KEYSTORE_PASS=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    (umask 077 && printf '%s\n' "$KEYSTORE_PASS" > "$KEYSTORE_PASS_FILE")
  fi
  keytool -genkeypair -keystore "$KEYSTORE" -alias "$KEYSTORE_ALIAS" \
    -storepass "$KEYSTORE_PASS" -keypass "$KEYSTORE_PASS" \
    -keyalg RSA -keysize 2048 -validity 36500 \
    -dname "CN=Rebrander" &>/dev/null \
    || fail "Failed to generate keystore."
  ok "Keystore created. Back up ${KEYSTORE} and its password file ${KEYSTORE_PASS_FILE} — future updates must be signed with this key to keep app data."
elif [[ -z "${KEYSTORE_PASS:-}" ]]; then
  [[ -f "$KEYSTORE_PASS_FILE" ]] \
    || fail "No password for ${KEYSTORE}. Set KEYSTORE_PASS or put it in ${KEYSTORE_PASS_FILE}."
  KEYSTORE_PASS=$(tr -d '\r\n' < "$KEYSTORE_PASS_FILE")
fi

SIGNED_DIR="${WORK_DIR}/signed"
info "Signing APK with uber-apk-signer (v2+v3)..."
java -jar "$UBER_SIGNER_JAR" -a "$UNSIGNED_APK" -o "$SIGNED_DIR" \
  --ks "$KEYSTORE" --ksAlias "$KEYSTORE_ALIAS" \
  --ksPass "$KEYSTORE_PASS" --ksKeyPass "$KEYSTORE_PASS" 2>&1 | tail -5

SIGNED_APK=$(find "$SIGNED_DIR" -name "*.apk" ! -name "*.idsig" | head -1)
if [[ -z "$SIGNED_APK" ]] || [[ ! -f "$SIGNED_APK" ]]; then
  fail "Signing failed — no signed APK produced."
fi
ok "APK signed: $(basename "$SIGNED_APK")"

# Copy out of build/, which the next run wipes before it starts
mkdir -p "$DIST_DIR"
DIST_APK="${DIST_DIR}/${APP}-${RELEASE}.apk"
cp "$SIGNED_APK" "$DIST_APK"

# ──────────────────────────── install on device ───────────────────
# Back up app data via run-as. Only works for debuggable builds (TizenTube is).
backup_app_data() {
  local out="$1" dirs
  adb shell run-as "$APP_PACKAGE" true &>/dev/null || return 1
  adb shell am force-stop "$APP_PACKAGE" &>/dev/null || true
  # Skip cache/ and code_cache/ (can be hundreds of MB, regenerated on launch)
  dirs=$(adb shell run-as "$APP_PACKAGE" ls 2>/dev/null | tr -d "\r" | grep -v -x -E "cache|code_cache" | tr "\n" " ")
  [[ -n "${dirs// /}" ]] || return 1
  # shellcheck disable=SC2086
  adb exec-out run-as "$APP_PACKAGE" tar -cf - $dirs > "$out" || return 1
  [[ -s "$out" ]] && tar -tf - < "$out" &>/dev/null
}

restore_app_data() {
  local in="$1"
  adb shell run-as "$APP_PACKAGE" true &>/dev/null || return 1
  adb shell am force-stop "$APP_PACKAGE" &>/dev/null || true
  adb exec-in run-as "$APP_PACKAGE" tar -xf - < "$in"
}

if [[ "$DRY_RUN" == true ]]; then
  info "Dry run — skipping install. Signed APK at: ${DIST_APK}"
else
  # Every build is signed with the same dedicated keystore, so an app that was
  # already rebranded can be updated in place, keeping its settings and logins.
  # If the installed copy has a different signature (upstream release, or a
  # build signed with another key), its data is backed up via run-as, the app
  # is reinstalled, and the data restored.
  IS_INSTALLED=false
  PACKAGES=$(adb shell pm list packages 2>/dev/null | tr -d "\r")
  grep -q -x "package:${APP_PACKAGE}" <<<"$PACKAGES" && IS_INSTALLED=true
  INSTALL_OUT=""

  if [[ "$IS_INSTALLED" == true && "$FORCE_CLEAN_INSTALL" != true ]]; then
    info "Updating ${APP_PACKAGE} in place (keeping app data)..."
    INSTALL_OUT=$(adb install -r "$SIGNED_APK" 2>&1) || true
    if grep -q "Success" <<<"$INSTALL_OUT"; then
      ok "Updated in place — app data preserved."
    elif grep -q "INSTALL_FAILED_UPDATE_INCOMPATIBLE" <<<"$INSTALL_OUT"; then
      warn "Installed copy is signed with a different key — in-place update not possible."
      mkdir -p "$BACKUP_DIR"
      BACKUP_FILE="${BACKUP_DIR}/${APP_PACKAGE}-$(date +%Y%m%d-%H%M%S).tar"
      info "Backing up app data to ${BACKUP_FILE}..."
      if backup_app_data "$BACKUP_FILE"; then
        ok "App data backed up ($(du -h "$BACKUP_FILE" | cut -f1))."
      else
        rm -f "$BACKUP_FILE"; BACKUP_FILE=""
        warn "Could not back up app data (app not debuggable?). Reinstalling will wipe settings and logins."
        read -rp "       Uninstall and reinstall anyway? [y/N] " answer || answer=""
        [[ "${answer,,}" == "y" ]] || fail "Aborted — the existing install was left untouched."
      fi

      info "Uninstalling old ${APP_LABEL} (${APP_PACKAGE})..."
      adb uninstall "$APP_PACKAGE" &>/dev/null || true
      info "Installing rebranded APK..."
      INSTALL_OUT=$(adb install "$SIGNED_APK" 2>&1) || true

      if [[ -n "$BACKUP_FILE" ]] && grep -q "Success" <<<"$INSTALL_OUT"; then
        info "Restoring app data..."
        if restore_app_data "$BACKUP_FILE"; then
          ok "App data restored."
        else
          warn "Restore failed. Backup kept at ${BACKUP_FILE}."
        fi
      fi
    fi
  else
    if [[ "$IS_INSTALLED" == true ]]; then
      warn "Clean install — ${APP_PACKAGE} settings and logins will be lost."
      info "Uninstalling old ${APP_LABEL} (${APP_PACKAGE})..."
      adb uninstall "$APP_PACKAGE" &>/dev/null || true
    fi
    info "Installing rebranded APK..."
    INSTALL_OUT=$(adb install "$SIGNED_APK" 2>&1) || true
  fi

  if grep -q "Success" <<<"$INSTALL_OUT"; then
    ok "Successfully installed! '${NEW_APP_NAME}' is now on your device."
  else
    echo "$INSTALL_OUT" | tail -3
    fail "Installation failed. Check the output above."
  fi
fi

# ──────────────────────────── cleanup ─────────────────────────────
info "Signed APK: ${DIST_APK}"
info "Working directory: ${WORK_DIR}"
echo ""
ok "All done! ${APP_LABEL} is now disguised as '${NEW_APP_NAME}' on your device."
