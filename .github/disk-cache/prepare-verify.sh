#!/bin/bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
mkdir -p evidence
run() {
  local name=$1
  shift
  "$@" > "evidence/$name.log" 2>&1 || { tail -80 "evidence/$name.log"; return 1; }
  tail -3 "evidence/$name.log"
}
run java-host Scripts/build-java-host.sh
if [[ ! -x build/ScriptHost/node ]]; then run script-host Scripts/build-script-host.sh; fi
if [[ ! -x build/PythonHost/python/bin/python3 ]]; then run python-host Scripts/build-python-host.sh; fi
# Restored runtime bundles include source files. Refresh them from this checkout.
cp Runtime/ScriptHost/host.mjs Runtime/ScriptHost/LICENSE.assets build/ScriptHost/
cp Runtime/sandbox/spider.sb build/ScriptHost/
mkdir -p build/ScriptHost/assets/js
rsync -a --delete Sources/TVCore/ScriptAssets/js/ build/ScriptHost/assets/js/
cp Runtime/PythonHost/host.py Runtime/PythonHost/cancellation.py build/PythonHost/
cp Runtime/sandbox/spider.sb build/PythonHost/
rsync -a --delete --delete-excluded --exclude '__pycache__' Runtime/PythonHost/base/ build/PythonHost/base/
build/PythonHost/python/bin/python3 -I -m compileall -q -f \
  build/PythonHost/base build/PythonHost/host.py build/PythonHost/cancellation.py
cmp Runtime/ScriptHost/host.mjs build/ScriptHost/host.mjs
cmp Runtime/PythonHost/host.py build/PythonHost/host.py
cmp Runtime/PythonHost/cancellation.py build/PythonHost/cancellation.py
diff -qr -x __pycache__ Runtime/PythonHost/base build/PythonHost/base
diff -qr Sources/TVCore/ScriptAssets/js build/ScriptHost/assets/js
shasum -a 256 Runtime/ScriptHost/host.mjs build/ScriptHost/host.mjs \
  Runtime/PythonHost/host.py build/PythonHost/host.py \
  Runtime/PythonHost/cancellation.py build/PythonHost/cancellation.py \
  > evidence/runtime-source-hashes.txt
for target in ios tvos; do
  case "$target" in ios) platform=iphoneos ;; tvos) platform=appletvos ;; esac
  if [[ ! -f "build/AppleRuntime/$platform/lib/libTVAppleRuntime.a" ]]; then
    run "runtime-$target" Scripts/package-apple-runtime.sh "$target"
  fi
  Scripts/sync-apple-javahost.sh "$platform"
  Scripts/check-apple-runtime.sh "build/AppleRuntime/$platform"
done
Scripts/check-java-host.sh build/JavaHost/host.jar
if [[ "${MODE:-verify}" != runtimes ]]; then xcodegen generate; fi
df -h .
