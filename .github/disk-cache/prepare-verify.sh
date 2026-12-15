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
