#!/bin/bash
# Builds the iOS and Mac apps with their extensions and the Apple TV app from this checkout, and
# runs the unit tests.
# CI runs this on GitHub's macOS runner (.github/workflows/ci.yml); run it yourself to check a
# clean checkout.
#
#   DERIVED_DATA   where builds go (default: build-ci/ in the checkout)
#   SIM_NAME       the iOS simulator to test on (default: "Girafana CI"). Two runs on one simulator
#                  kill each other, so give a second local run its own.
#   SKIP_STOREKIT  1 skips the local StoreKit test, which hangs on GitHub's runner (ci.yml sets it)
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH"

DERIVED_DATA="${DERIVED_DATA:-$PWD/build-ci}"
SIM_NAME="${SIM_NAME:-Girafana CI}"
SKIP_STOREKIT="${SKIP_STOREKIT:-0}"
STOREKIT_TEST=GirafanaTests/GirafanaTests/testLocalStoreKitConfigurationLoadsAndPurchases
SIM_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-17"

step() { printf '\n==> %s\n' "$1"; }

step "Generating the Xcode project"
command -v xcodegen >/dev/null || brew install --quiet xcodegen
xcodegen generate --quiet

# A simulator of its own, so a run never touches the ones open in the Device panel.
step "Finding the $SIM_NAME simulator"
sim_id=$(xcrun simctl list devices available -j |
  jq -r --arg name "$SIM_NAME" '[.devices[][] | select(.name == $name)][0].udid // empty')
new_sim=false
if [ -z "$sim_id" ]; then
  runtime=$(xcrun simctl list runtimes available -j |
    jq -r '[.runtimes[] | select(.identifier | test("SimRuntime\\.iOS-[0-9-]+$"))] | last | .identifier // empty')
  [ -n "$runtime" ] || { echo "No iOS simulator runtime installed" >&2; exit 1; }
  sim_id=$(xcrun simctl create "$SIM_NAME" "$SIM_TYPE" "$runtime")
  new_sim=true
  echo "Created $sim_id on $runtime"
else
  echo "Using $sim_id"
fi

ios_test() {
  xcodebuild test \
    -project Girafana.xcodeproj \
    -scheme Girafana \
    -destination "platform=iOS Simulator,id=$sim_id" \
    -derivedDataPath "$DERIVED_DATA/ios" \
    -quiet "$@"
}

# On a new simulator, the local StoreKit test finds no products in the first xcodebuild run,
# and retrying inside that run doesn't help. The next run passes, so a new simulator gets a
# throwaway run of that test first. This also does the build, so the real run doesn't redo it.
if $new_sim && [ "$SKIP_STOREKIT" != 1 ]; then
  step "Warming up StoreKit on the new simulator"
  # It sometimes hangs instead of failing, so it gets 20 minutes, build included.
  ios_test -only-testing:$STOREKIT_TEST \
    > /dev/null 2>&1 &
  warmup=$!
  # The watchdog checks every 5 seconds, so it never outlives the warm-up by more than that.
  (
    for _ in $(seq 240); do
      sleep 5
      kill -0 "$warmup" 2>/dev/null || exit 0
    done
    kill "$warmup" 2>/dev/null || exit 0
    # The test host stays behind on the simulator and would crash the real run, so start it fresh.
    echo "Warm-up timed out; restarting the simulator and going on"
    xcrun simctl shutdown "$sim_id" >/dev/null 2>&1 || true
  ) &
  watchdog=$!
  wait "$warmup" || true
  wait "$watchdog" || true
fi

step "iOS: build the app with its extensions and run the unit tests"
if [ "$SKIP_STOREKIT" = 1 ]; then
  ios_test -skip-testing:$STOREKIT_TEST
else
  ios_test
fi

# Without signing: the Mac entitlements need a provisioning profile, and this only checks
# that the app and its extension build.
step "macOS: build the app with its extension"
xcodebuild build \
  -project Girafana.xcodeproj \
  -scheme GirafanaMac \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA/mac" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

# The tvOS platform is a separate download in Xcode: `xcodebuild -downloadPlatform tvOS`.
step "tvOS: build the Apple TV app"
xcodebuild build \
  -project Girafana.xcodeproj \
  -scheme GirafanaTV \
  -destination "generic/platform=tvOS Simulator" \
  -derivedDataPath "$DERIVED_DATA/tv" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

step "All good"
