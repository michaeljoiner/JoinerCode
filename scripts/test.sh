#!/bin/zsh
# Runs the whole test suite through the build lock.
# The daemon socket tests block on poll() while waiting for events, which starves Swift's
# cooperative pool when they run beside other suites, so they run serially on their own.
set -e
cd "${0:A:h}/.."
scripts/with-build-lock.sh xcrun swift test --skip JoinerDaemonKitTests "$@"
scripts/with-build-lock.sh xcrun swift test --filter JoinerDaemonKitTests --no-parallel "$@"
