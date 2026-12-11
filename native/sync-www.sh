#!/usr/bin/env bash
# Refresh native/www/ from the web build in the repo root.
# Mirrors the asset set of the AOKYAMA repo root, EXCEPT:
#   - sw.js is intentionally NOT copied (service workers are not used
#     inside Capacitor).
#   - manifest.webmanifest is intentionally NOT copied (PWA manifest is
#     ignored by the native shells).
#   - Course data files ARE copied: the team's current builds split the
#     syllabus into courses-light.js (defines window.__LIGHT, required by
#     the course picker) and courses-rich-*.js / *.json (detail data,
#     loaded on demand). Without them the native timetable shows no
#     courses. (Fixed 2026-12-07: the master5-era assumption that the
#     syllabus was inline in index.html no longer holds.)
#   - plan-meta.js IS copied (master27): the detail plan-meta loader
#     fetches it relative to the app root; without it the native app
#     silently falls back to text-extracted part headings.
#   - splash art is NOT copied from ../ : the web splash is an inline
#     base64 image in index.html. The native launch image lives in
#     assets/splash.jpg and is regenerated into the platform projects
#     by @capacitor/assets.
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

cp "$APP_DIR/courses-light.js" "$WWW_DIR/courses-light.js"
for f in "$APP_DIR"/courses-rich-*.js "$APP_DIR"/courses-rich-*.json; do
  if [ -f "$f" ]; then
    cp "$f" "$WWW_DIR/"
  fi
done

#   - deferred-regplan.js / deferred-i18n.js ARE copied (master42):
#     index.html loads them dynamically after first paint (bridges);
#     without them the native app cannot open 履修登録 or switch
#     languages (404 on file://). sw.js / manifest.webmanifest stay
#     excluded (not used inside Capacitor).
cp "$APP_DIR/deferred-regplan.js" "$WWW_DIR/deferred-regplan.js"
cp "$APP_DIR/deferred-i18n.js" "$WWW_DIR/deferred-i18n.js"

if [ -f "$APP_DIR/plan-meta.js" ]; then
  cp "$APP_DIR/plan-meta.js" "$WWW_DIR/plan-meta.js"
else
  echo "WARN: plan-meta.js not found in repo root — native app will use the no-meta fallback"
fi

echo "www/ refreshed:"
ls -la "$WWW_DIR" "$WWW_DIR/icons"
md5sum "$WWW_DIR/index.html"
