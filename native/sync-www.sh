#!/usr/bin/env bash
# Refresh native/www/ from the master5 web build in the repo root.
# Mirrors the asset set of the AOKYAMA repo root (master5), EXCEPT:
#   - sw.js is intentionally NOT copied (service workers are not used
#     inside Capacitor).
#   - manifest.webmanifest is intentionally NOT copied (PWA manifest is
#     ignored by the native shells).
#   - courses-light.js is intentionally NOT copied: it is not in the repo
#     and not in the team's Worker deployment assets either (it 404s on the
#     live web app too). The 8,172 syllabus entries are inline in
#     index.html ("id": "NNNNNNN-..." pattern, verified in master5), so the
#     timetable works without it; window.__LIGHT just stays empty, exactly
#     like the live web app. If the team later ships courses-light.js,
#     drop it in the repo root and uncomment the copy line below.
#   - courses-rich-*.json are loaded on demand by the web app (fetch) and
#     are likewise not bundled; same 404 behaviour as the live web app.
#   - splash art is NOT copied from ../ : the web splash is an inline
#     base64 image in index.html. The native launch image lives in
#     assets/splash.jpg (master5's #app-splash, green Goucher chapel) and
#     is regenerated into the platform projects by @capacitor/assets.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # AOKYAMA repo root
WWW_DIR="$(cd "$(dirname "$0")" && pwd)/www"

mkdir -p "$WWW_DIR/icons"

cp "$APP_DIR/index.html"   "$WWW_DIR/index.html"
cp "$APP_DIR/terms.html"   "$WWW_DIR/terms.html"
cp "$APP_DIR/privacy.html" "$WWW_DIR/privacy.html"

for f in icon-192.png icon-512.png icon-180.png; do
  if [ -f "$APP_DIR/icons/$f" ]; then
    cp "$APP_DIR/icons/$f" "$WWW_DIR/icons/$f"
  else
    echo "WARN: icons/$f not found in repo root — native app will lack it"
  fi
done

# cp "$APP_DIR/courses-light.js" "$WWW_DIR/courses-light.js"  # see header

echo "www/ refreshed:"
ls -la "$WWW_DIR" "$WWW_DIR/icons"
md5sum "$WWW_DIR/index.html"
