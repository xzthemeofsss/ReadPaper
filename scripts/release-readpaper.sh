#!/usr/bin/env bash
# Build, sign, verify, and publish a ReadPaper macOS arm64 release + OTA package + signed latest.json.
# Works both locally (using ~/.config/readpaper-keys) and in GitHub Actions (KEY_DIR env).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export PATH="$HOME/.local/bin:$PATH"
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.99.1}"

KEY_DIR="${READPAPER_KEY_DIR:-$HOME/.config/readpaper-keys}"
REPO="${GITHUB_REPOSITORY:-xzthemeofsss/ReadPaper}"
INSTALL_LOCAL="${READPAPER_INSTALL_LOCAL:-0}"

for req in updater.secret release.secret release.cert; do
  if [[ ! -f "$KEY_DIR/$req" ]]; then
    echo "ERROR: missing signing key file: $KEY_DIR/$req" >&2
    exit 1
  fi
done

eval "$(python3 - <<'PY'
import json, shlex
cfg = json.load(open("nsh.json"))
print(f"VERSION={shlex.quote(str(cfg['version']))}")
print(f"BUILD={shlex.quote(str(cfg['build']))}")
print(f"APP_ID={shlex.quote(str(cfg['id']))}")
print(f"APP_NAME={shlex.quote(str(cfg['name']))}")
PY
)"

TAG="v${VERSION}-b${BUILD}"
COMMIT_SHA="$(git rev-parse HEAD)"

echo "==> Building ${APP_NAME} ${TAG} (${APP_ID}) at ${COMMIT_SHA:0:7}..."
source "$ROOT_DIR/scripts/release-macos.sh"
sip_use_macos_rust
bash scripts/prepare.sh

rm -rf .nsh/out-arm64 release-out
mkdir -p .nsh/out-arm64 release-out

nsh package --target macos --arch arm64 -o .nsh/out-arm64 --app-version "${VERSION}" --build "${BUILD}"

APP_BUNDLE=".nsh/out-arm64/${APP_NAME}.app"
test -x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

cargo build --release --manifest-path ext/sip-cli/Cargo.toml --target aarch64-apple-darwin --target-dir ext/sip-cli/target
cp -f ext/sip-cli/target/aarch64-apple-darwin/release/sip-cli "${APP_BUNDLE}/Contents/MacOS/sip-cli"
chmod +x "${APP_BUNDLE}/Contents/MacOS/sip-cli"

strip "${APP_BUNDLE}/Contents/MacOS/sip-cli"
strip -x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
python3 -B scripts/macos_sign.py sign "${APP_BUNDLE}" --identity "${SIP_LOCAL_SIGN_IDENTITY:-}"
python3 -B scripts/macos_sign.py verify "${APP_BUNDLE}"

ARCHIVE="release-out/${APP_NAME}-${VERSION}-macos-aarch64.tar.gz"
COPYFILE_DISABLE=1 tar -czf "${ARCHIVE}" -C .nsh/out-arm64 "${APP_NAME}.app"

PKG_FILE="release-out/${APP_ID}-${BUILD}.nshpkg"
nsh publish \
  --key "${KEY_DIR}/release.secret" \
  --cert "${KEY_DIR}/release.cert" \
  --app-version "${VERSION}" \
  --build "${BUILD}" \
  --source-map none \
  -o "${PKG_FILE}"

cat > release-out/release-notes.md <<EOF
ReadPaper v${VERSION} (build ${BUILD}) — synced from upstream joeseesun/sip.

Recent commits:
$(git log -n 8 --pretty=format:'- %s (%h)')
EOF

nsh update-manifest \
  "${ARCHIVE}" \
  --package "${PKG_FILE}" \
  --key "${KEY_DIR}/updater.secret" \
  --base-url "https://github.com/${REPO}/releases/download/${TAG}" \
  --notes release-out/release-notes.md \
  -o release-out

test -s release-out/latest.json
test -s release-out/latest.json.sig
echo "==> Generated latest.json:"
cat release-out/latest.json

ASSETS=(
  "${ARCHIVE}"
  "${PKG_FILE}"
  "release-out/latest.json"
  "release-out/latest.json.sig"
)
if [[ -f release-out/notes.md ]]; then
  ASSETS+=("release-out/notes.md")
fi

echo "==> Publishing GitHub Release ${TAG} to ${REPO}..."
if gh release view "${TAG}" --repo "${REPO}" >/dev/null 2>&1; then
  gh release upload "${TAG}" "${ASSETS[@]}" --clobber --repo "${REPO}"
  gh release edit "${TAG}" --latest --notes-file release-out/release-notes.md --repo "${REPO}"
else
  gh release create "${TAG}" "${ASSETS[@]}" \
    --repo "${REPO}" \
    --target "${COMMIT_SHA}" \
    --title "${APP_NAME} v${VERSION} (build ${BUILD})" \
    --notes-file release-out/release-notes.md \
    --latest
fi

if [[ "${INSTALL_LOCAL}" == "1" ]]; then
  echo "==> Installing signed ${APP_NAME}.app to /Applications/${APP_NAME}.app..."
  osascript -e "quit app \"${APP_NAME}\"" 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/${APP_NAME}.app"
  ditto "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
  python3 -B scripts/macos_sign.py verify "/Applications/${APP_NAME}.app"
  mkdir -p "$HOME/.local/bin"
  ln -sf "/Applications/${APP_NAME}.app/Contents/MacOS/sip-cli" "$HOME/.local/bin/readpaper"
  ln -sf "/Applications/${APP_NAME}.app/Contents/MacOS/sip-cli" "$HOME/.local/bin/sip"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/${APP_NAME}.app"
  open "/Applications/${APP_NAME}.app"
fi

echo "==> Done: https://github.com/${REPO}/releases/tag/${TAG}"
