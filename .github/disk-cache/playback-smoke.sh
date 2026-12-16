#!/bin/bash
# Run on the same macOS runner after the existing app build. No app compilation is needed.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
REPO=$PWD
QA_SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OUT="$REPO/build/PlaybackSmoke"
EVIDENCE="$REPO/evidence/playback-smoke"
APP=${SMOKE_APP:-$REPO/build/DiskCacheScreens-macOS/DerivedData/Build/Products/Debug/DiskCacheScreens.app}
if [[ ! -d "$APP" ]]; then APP="$REPO/build/Verify-mac/Build/Products/Debug/TVBox-macOS.app"; fi
if [[ ! -d "$APP" ]]; then echo 'Build the macOS app before running playback smoke.' >&2; exit 1; fi
mkdir -p "$OUT/media" "$EVIDENCE"
cp "$QA_SCRIPTS/PlaybackSmoke.swift" "$OUT/PlaybackSmoke.swift"
if ! command -v ffmpeg >/dev/null; then
  brew install ffmpeg
fi
if [[ ! -f "$OUT/media/clip.mp4" ]]; then
  ffmpeg -hide_banner -loglevel error -f lavfi -i 'testsrc2=size=640x360:rate=24' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000' -t 120 \
    -c:v libx264 -preset ultrafast -b:v 4M -minrate 4M -maxrate 4M -bufsize 8M \
    -g 48 -pix_fmt yuv420p -c:a aac -movflags +faststart "$OUT/media/clip.mp4"
fi
if [[ ! -f "$OUT/media/clip.mkv" ]]; then
  ffmpeg -hide_banner -loglevel error -i "$OUT/media/clip.mp4" -c copy "$OUT/media/clip.mkv"
fi
PORT=${SMOKE_PORT:-8784}
if lsof -tiTCP:"$PORT" -sTCP:LISTEN >/dev/null; then echo "Fixture port $PORT is occupied." >&2; exit 1; fi
bash "$QA_SCRIPTS/playback-fixture-server.sh" "$OUT/media" "$PORT" > "$EVIDENCE/server.log" 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT
curl --noproxy '*' --fail --silent --show-error --retry 30 --retry-delay 1 --retry-connrefused \
  "http://127.0.0.1:$PORT/config.json" > /dev/null
python3 - "$OUT" "$APP" "$EVIDENCE" "$PORT" <<'PY'
import json
import pathlib
import sys
out, app, evidence, port = sys.argv[1:]
out = pathlib.Path(out)
environment = {
    'SMOKE_APP': app, 'SMOKE_OUTPUT': evidence, 'SMOKE_BASE': f'http://127.0.0.1:{port}',
    'SMOKE_MP4_BYTES': str((out / 'media/clip.mp4').stat().st_size),
}
project = {
    'name': 'PlaybackSmoke',
    'options': {'deploymentTarget': {'macOS': '15.0'}},
    'targets': {'PlaybackSmokeTests': {
        'type': 'bundle.ui-testing', 'platform': 'macOS',
        'sources': [{'path': 'PlaybackSmoke.swift'}],
        'settings': {'SWIFT_VERSION': '6.0', 'GENERATE_INFOPLIST_FILE': True,
                     'PRODUCT_BUNDLE_IDENTIFIER': 'com.tvbox.yingxia.qa.playback-smoke-tests'},
    }},
    'schemes': {'PlaybackSmoke': {
        'build': {'targets': {'PlaybackSmokeTests': ['test']}},
        'test': {'targets': ['PlaybackSmokeTests'], 'environmentVariables': environment},
    }},
}
(out / 'project.yml').write_text(json.dumps(project, indent=2), encoding='utf-8')
PY
xcodegen generate --spec "$OUT/project.yml"
xcodebuild -project "$OUT/PlaybackSmoke.xcodeproj" -scheme PlaybackSmoke \
  -destination 'platform=macOS' -derivedDataPath "$OUT/DerivedData" \
  -resultBundlePath "$EVIDENCE/PlaybackSmoke.xcresult" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
  -maximum-test-execution-time-allowance 180 -collect-test-diagnostics never test \
  > "$EVIDENCE/xcodebuild.log" 2>&1 || { tail -100 "$EVIDENCE/xcodebuild.log"; exit 1; }
python3 - "$EVIDENCE" <<'PY'
import json
import pathlib
import sys
for path in sorted(pathlib.Path(sys.argv[1]).glob('*.json')):
    report = json.loads(path.read_text())
    print(path.stem, {key: report[key] for key in ('firstFrame', 'positiveDiskFile', 'largestDiskFile')})
PY
