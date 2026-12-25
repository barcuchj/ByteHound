#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="1.0.0"
ARCH="$(uname -m)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/ByteHound.app"
DMG_STAGE="$BUILD_DIR/dmg_stage"
DMG_OUT="$BUILD_DIR/ByteHound-${VERSION}-${ARCH}.dmg"

# Ensure latest release app bundle exists
"$ROOT_DIR/Scripts/build-app.sh"

echo "==> Preparing DMG staging directory..."
rm -rf "$DMG_STAGE" "$DMG_OUT"
mkdir -p "$DMG_STAGE"

cp -R "$APP_BUNDLE" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"

# Beginner-friendly visual First Launch guide directly inside the DMG!
cat > "$DMG_STAGE/HOW TO OPEN (First Launch).html" << 'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>ByteHound — How to Open on macOS</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; max-width: 720px; margin: 32px auto; padding: 0 20px; color: #1c1917; background: #faf6f0; line-height: 1.55; }
  h1 { color: #b86908; margin-bottom: 4px; }
  .sub { color: #574d42; margin-top: 0; }
  .card { background: #fff; border: 1px solid #ded2c2; border-radius: 12px; padding: 18px 22px; margin: 16px 0; }
  .step { font-weight: 700; color: #b86908; font-size: 1.05em; }
  code { background: #f2eae0; padding: 3px 7px; border-radius: 6px; font-family: ui-monospace, SF Mono, monospace; font-size: 0.92em; }
  pre { background: #1e1a16; color: #f5efe7; padding: 12px 14px; border-radius: 8px; overflow-x: auto; }
  .pill { display: inline-block; background: #e8961e; color: #fff; font-weight: 600; padding: 2px 10px; border-radius: 999px; font-size: 0.85em; }
</style>
</head>
<body>
  <h1>ByteHound — First Launch Guide</h1>
  <p class="sub">Free &amp; Open-Source macOS Disk Analyzer by <a href="https://apify.com/forgecrawl?fpr=forgecrawl">ForgeCrawl Labs</a></p>

  <div class="card">
    <p><span class="step">Step 1 — Install:</span> Drag <b>ByteHound.app</b> into the <b>Applications</b> folder.</p>
    <p><span class="step">Step 2 — First open:</span> Because ByteHound is a 100% free open-source app without a paid $99/year Apple certificate, macOS may show <i>“Apple could not verify ByteHound”</i>. Click <b>Done</b> (or <b>OK</b>).</p>
    <p><span class="step">Step 3 — Allow once:</span> Open <b>System Settings → Privacy &amp; Security</b>, scroll down to the Security section, and click <span class="pill">Open Anyway</span>.</p>
    <p>That’s it! After that one-time click, ByteHound opens normally forever.</p>
  </div>

  <div class="card">
    <p><b>Český návod (první spuštění):</b></p>
    <ol>
      <li>Přetáhněte <b>ByteHound.app</b> do složky <b>Aplikace</b>.</li>
      <li>Pokud macOS napoprvé zobrazí hlášku o neověřeném vývojáři, klikněte na <b>Hotovo</b>.</li>
      <li>Otevřete <b>Nastavení systému → Soukromí a zabezpečení</b>, sjeďte dolů a klikněte na <span class="pill">Otevřít i přesto</span>.</li>
    </ol>
  </div>

  <div class="card">
    <p><b>Power-user Terminal shortcut:</b></p>
    <pre>xattr -dr com.apple.quarantine /Applications/ByteHound.app</pre>
  </div>
</body>
</html>
EOF

echo "==> Creating compressed DMG at $DMG_OUT..."
hdiutil create -volname "ByteHound $VERSION" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_OUT" >/dev/null
rm -rf "$DMG_STAGE"

echo "==> DMG ready: $DMG_OUT ($(du -h "$DMG_OUT" | cut -f1))"

