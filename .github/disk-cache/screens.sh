#!/bin/bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
REPO=$PWD
QA_SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
EVIDENCE="$REPO/evidence"
mkdir -p "$EVIDENCE/screenshots"
BASE=${BASE:?Expected the before-change commit in BASE}
BEFORE="$REPO/build/DiskCacheBefore"
if [[ -e "$BEFORE" ]]; then
  echo "The screenshot baseline already exists: $BEFORE" >&2
  exit 1
fi
mkdir -p "$BEFORE"
git archive "$BASE" | tar -x -C "$BEFORE"

# Each snapshot uses its own app identifier and throwaway simulators.
SIMULATORS=()
QA_SERVER_PID=
cleanup() {
  if [[ -n "$QA_SERVER_PID" ]]; then kill "$QA_SERVER_PID" 2>/dev/null || true; fi
  for simulator in "${SIMULATORS[@]+"${SIMULATORS[@]}"}"; do
    xcrun simctl shutdown "$simulator" 2>/dev/null || true
    xcrun simctl delete "$simulator" 2>/dev/null || true
  done
}
trap cleanup EXIT

if lsof -tiTCP:8776 -sTCP:LISTEN >/dev/null; then
  echo 'The settings fixture port 8776 is already occupied.' >&2
  exit 1
fi
python3 -u Scripts/qa-server.py --port 8776 > "$EVIDENCE/screens-server.log" 2>&1 &
QA_SERVER_PID=$!
curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 5 \
  --retry 60 --retry-delay 2 --retry-max-time 120 --retry-connrefused \
  http://127.0.0.1:8776/empty-config.json > /dev/null
kill -0 "$QA_SERVER_PID"

xcrun simctl list runtimes --json > "$EVIDENCE/screens-runtimes.json"
python3 - "$EVIDENCE/screens-runtimes.json" <<'PY' > "$EVIDENCE/screens-missing-runtimes.txt"
import json
import pathlib
import sys

runtimes = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding='utf-8'))['runtimes']
for platform in ('iOS', 'tvOS'):
    if not any(runtime.get('isAvailable')
               and f'.{platform}-' in runtime['identifier']
               and int(runtime['version'].split('.')[0]) >= 26 for runtime in runtimes):
        print(platform)
PY
while IFS= read -r platform; do
  sdk=iphonesimulator
  if [[ "$platform" == tvOS ]]; then sdk=appletvsimulator; fi
  version=$(xcrun --sdk "$sdk" --show-sdk-version)
  xcodebuild -downloadPlatform "$platform" -buildVersion "$version" -architectureVariant arm64 \
    > "$EVIDENCE/screens-install-$platform.log" 2>&1 || {
      tail -80 "$EVIDENCE/screens-install-$platform.log"
      exit 1
    }
done < "$EVIDENCE/screens-missing-runtimes.txt"
xcrun simctl list runtimes --json > "$EVIDENCE/screens-runtimes.json"
xcrun simctl list devicetypes --json > "$EVIDENCE/screens-device-types.json"
python3 - "$EVIDENCE" <<'PY' > "$EVIDENCE/screens-devices.tsv"
import json
import pathlib
import sys

evidence = pathlib.Path(sys.argv[1])
runtimes = json.loads((evidence / 'screens-runtimes.json').read_text(encoding='utf-8'))['runtimes']
device_types = json.loads((evidence / 'screens-device-types.json').read_text(encoding='utf-8'))['devicetypes']

def version(runtime):
    return tuple(int(part) for part in runtime['version'].split('.'))

def runtime_for(platform):
    candidates = [runtime for runtime in runtimes if runtime.get('isAvailable')
                  and f'.{platform}-' in runtime['identifier'] and version(runtime) >= (26,)]
    if not candidates:
        raise SystemExit(f'No available {platform} 26 or newer simulator runtime')
    return max(candidates, key=version)['identifier']

def device_for(names):
    for name in names:
        match = next((device for device in device_types if device['name'] == name), None)
        if match:
            return match['identifier']
    raise SystemExit(f'No simulator device type found for {names}')

ios = runtime_for('iOS')
tv = runtime_for('tvOS')
devices = [
    ('iphone', ios, ['iPhone 17 Pro', 'iPhone 16 Pro']),
    ('ipad', ios, ['iPad Pro 11-inch (M4)', 'iPad Pro 11-inch (M5)', 'iPad Air 11-inch (M3)']),
    ('tvos', tv, ['Apple TV 4K (3rd generation) (at 1080p)', 'Apple TV 4K (3rd generation)']),
]
for label, runtime, names in devices:
    print(label, runtime, device_for(names), sep='\t')
PY
while IFS=$'\t' read -r label runtime device; do
  simulator=$(xcrun simctl create "Disk Cache QA $label" "$device" "$runtime")
  SIMULATORS+=("$simulator")
  printf '%s\t%s\n' "$label" "$simulator" >> "$EVIDENCE/screens-simulators.tsv"
done < "$EVIDENCE/screens-devices.tsv"

for revision in before after; do
  SOURCE=$REPO
  if [[ "$revision" == before ]]; then
    SOURCE=$BEFORE
    for lib in sherpa-onnx ffmpeg libass mpv; do
      (cd "$SOURCE" && "Scripts/build-apple-$lib.sh") > "$EVIDENCE/before-$lib.log" 2>&1 || {
        tail -60 "$EVIDENCE/before-$lib.log"
        exit 1
      }
    done
    if [[ -f "$SOURCE/Scripts/build-apple-aether.sh" ]]; then
      (cd "$SOURCE" && DEVELOPER_DIR=/Applications/Xcode_26.2.app/Contents/Developer Scripts/build-apple-aether.sh) > "$EVIDENCE/before-aether.log" 2>&1 || {
        tail -60 "$EVIDENCE/before-aether.log"
        exit 1
      }
    fi
  fi

  for platform in macOS iOS tvOS; do
    OUT="$SOURCE/build/DiskCacheScreens-$platform"
    mkdir -p "$OUT"
    sed "s/__QA_REVISION__/$revision/g" "$QA_SCRIPTS/SettingsScreens.swift" > "$OUT/SettingsScreens.swift"
    cat > "$OUT/RuntimeUnavailable.c" <<'C'
#include <string.h>
char *TVAppleRuntimeRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"JAR runtime excluded from isolated settings UI tests\"}");
}
char *TVPythonRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"Python runtime excluded from isolated settings UI tests\"}");
}
C
    python3 - "$platform" "$revision" "$SOURCE" "$OUT/project.yml" <<'PY'
import json
import pathlib
import plistlib
import re
import sys

platform, revision, source, output = sys.argv[1:]
original = (pathlib.Path(source) / 'project.yml').read_text(encoding='utf-8')
sources = [
    {'path': '../../App'}, {'path': 'RuntimeUnavailable.c'},
    {'path': f'../../Config/{platform}/Assets.xcassets'},
    {'path': '../../Config/AppIcons.xcassets'},
    {'path': '../../website/public/releases.json', 'buildPhase': 'resources'},
]
dependencies = [{'package': 'TVCore'}]
for framework in re.findall(r'^\s*- framework: (Vendor/Aether/Frameworks/[^\s]+)', original, re.MULTILINE):
    path = pathlib.Path(source) / framework
    if not (path / 'Info.plist').is_file():
        raise SystemExit(f'Missing Aether framework for the settings app: {path}')
    dependencies.append({'framework': f'../../{framework}', 'embed': True, 'link': False})
packages = {'TVCore': {'path': '../../Packages/TVCore'}}
settings = {
    'SWIFT_VERSION': '6.0',
    'OTHER_SWIFT_FLAGS': '$(inherited) -Xfrontend -disable-dynamic-actor-isolation',
    'PRODUCT_BUNDLE_IDENTIFIER': f'com.tvbox.yingxia.qa.disk-cache.{revision}',
    'ENABLE_DEBUG_DYLIB': False,
    'GENERATE_INFOPLIST_FILE': True,
    'ASSETCATALOG_COMPILER_APPICON_NAME': 'App Icon & Top Shelf Image' if platform == 'tvOS' else 'AppIcon',
}
for key in ('MARKETING_VERSION', 'CURRENT_PROJECT_VERSION'):
    match = re.search(r'^\s*' + key + r":\s*['\"]?([^'\"\s]+)", original, re.MULTILINE)
    if match:
        settings[key] = match.group(1)
properties = {
    'CFBundleDisplayName': 'Yingxia',
    'CFBundleDevelopmentRegion': 'en',
    'CFBundleLocalizations': ['en', 'zh-Hans', 'zh-Hant', 'ja', 'ko'],
    'UILaunchScreen': {},
    'NSAppTransportSecurity': {'NSAllowsArbitraryLoads': True},
}
production_info_path = pathlib.Path(source) / f'Config/Info-TVBox-{platform}.plist'
with production_info_path.open('rb') as file:
    production_info = plistlib.load(file)
for key in ('NSLocalNetworkUsageDescription', 'NSBonjourServices'):
    properties[key] = production_info[key]
if platform != 'tvOS':
    sources += [{'path': '../../Widgets/Shared'}, {'path': '../../Widgets/Resources'}]
    dependencies.append({'package': 'TVCore', 'product': 'WidgetData'})
if platform == 'macOS':
    packages['Sparkle'] = {'url': 'https://github.com/sparkle-project/Sparkle', 'exactVersion': '2.10.0'}
    packages['ColorfulX'] = {'url': 'https://github.com/Lakr233/ColorfulX', 'exactVersion': '6.2.1'}
    dependencies += [{'package': 'Sparkle'}, {'package': 'ColorfulX'}]
else:
    settings['TARGETED_DEVICE_FAMILY'] = '1,2' if platform == 'iOS' else '3'
    properties['UISupportedInterfaceOrientations'] = ['UIInterfaceOrientationPortrait']
app = {
    'type': 'application', 'platform': platform, 'sources': sources,
    'dependencies': dependencies, 'settings': settings,
    'info': {'path': 'Info.plist', 'properties': properties},
}
project = {
    'name': 'DiskCacheScreens',
    'options': {'deploymentTarget': {platform: '15.0' if platform == 'macOS' else '17.0'}},
    'packages': packages,
    'targets': {
        'DiskCacheScreens': app,
        'SettingsScreensTests': {
            'type': 'bundle.ui-testing', 'platform': platform,
            'sources': [{'path': 'SettingsScreens.swift'}],
            'dependencies': [{'target': 'DiskCacheScreens'}],
            'settings': {
                'SWIFT_VERSION': '6.0', 'GENERATE_INFOPLIST_FILE': True,
                'PRODUCT_BUNDLE_IDENTIFIER': f'com.tvbox.yingxia.qa.disk-cache-tests.{revision}',
            },
        },
    },
    'schemes': {'SettingsScreens': {
        'build': {'targets': {'DiskCacheScreens': 'all', 'SettingsScreensTests': ['test']}},
        'test': {'targets': ['SettingsScreensTests']},
    }},
}
pathlib.Path(output).write_text(json.dumps(project, indent=2), encoding='utf-8')
PY
    xcodegen generate --spec "$OUT/project.yml"
    DEVICES=(macos)
    if [[ "$platform" == iOS ]]; then DEVICES=(iphone ipad); fi
    if [[ "$platform" == tvOS ]]; then DEVICES=(tvos); fi
    for label in "${DEVICES[@]}"; do
      DESTINATION='platform=macOS'
      SIGNING=(CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO)
      simulator=
      if [[ "$platform" != macOS ]]; then
        simulator=$(awk -F '\t' -v device="$label" '$1 == device {print $2}' "$EVIDENCE/screens-simulators.tsv")
        xcrun simctl boot "$simulator" 2>/dev/null || true
        xcrun simctl bootstatus "$simulator" -b
        if [[ "$platform" == iOS ]]; then
          xcrun simctl ui "$simulator" appearance light
          xcrun simctl status_bar "$simulator" override --time '9:41' --batteryState charged --batteryLevel 100
        fi
        DESTINATION="platform=$platform Simulator,id=$simulator"
        SIGNING=(CODE_SIGNING_ALLOWED=NO)
      fi
      RESULT="$EVIDENCE/$revision-$label.xcresult"
      status=0
      xcodebuild -jobs "${JOBS:-3}" -project "$OUT/DiskCacheScreens.xcodeproj" -scheme SettingsScreens \
        -configuration Debug -destination "$DESTINATION" -derivedDataPath "$OUT/DerivedData" \
        -resultBundlePath "$RESULT" -only-testing:SettingsScreensTests/SettingsScreens/testPlaybackSettings \
        -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
        -maximum-test-execution-time-allowance 180 -collect-test-diagnostics never "${SIGNING[@]}" test \
        > "$EVIDENCE/$revision-$label.log" 2>&1 || status=$?
      if [[ -d "$RESULT" ]]; then
        xcrun xcresulttool export attachments --path "$RESULT" \
          --output-path "$EVIDENCE/attachments-$revision-$label" || true
      fi
      if [[ -n "$simulator" ]]; then xcrun simctl shutdown "$simulator"; fi
      if (( status )); then tail -100 "$EVIDENCE/$revision-$label.log"; exit "$status"; fi
      python3 - "$EVIDENCE" "$revision" "$label" <<'PY'
import json
import pathlib
import re
import shutil
import subprocess
import sys

evidence, revision, label = sys.argv[1:]
evidence = pathlib.Path(evidence)
exports = evidence / f'attachments-{revision}-{label}'

def attachments(value):
    if isinstance(value, list):
        for entry in value:
            yield from attachments(entry)
    elif isinstance(value, dict):
        if 'exportedFileName' in value:
            yield value
        for entry in value.values():
            yield from attachments(entry)

written = set()
for manifest in exports.glob('*.json'):
    for attachment in attachments(json.loads(manifest.read_text(encoding='utf-8'))):
        name = attachment.get('suggestedHumanReadableName', attachment.get('name', ''))
        match = re.search(r'pr-(before|after)-(playback-settings|avplayer-cache-settings|mpv-cache-settings)', name)
        if not match or match.group(1) != revision:
            continue
        suffix = {'playback-settings': '', 'avplayer-cache-settings': '-avplayer', 'mpv-cache-settings': '-mpv'}[match.group(2)]
        target = evidence / 'screenshots' / f'{revision}-{label}{suffix}.png'
        shutil.copy2(exports / attachment['exportedFileName'], target)
        subprocess.run(['sips', '-Z', '2000', str(target)], check=True, stdout=subprocess.DEVNULL)
        written.add(match.group(2))
        print(target)
required = {'playback-settings'}
if revision == 'after' and label == 'tvos':
    required.update({'avplayer-cache-settings', 'mpv-cache-settings'})
if not required.issubset(written):
    raise SystemExit(f'Missing screenshot attachments for {revision}/{label}: {required - written}')
PY
    done
  done
done
printf 'Captured before and after playback settings on macOS, iPhone, iPad and tvOS.\n'
