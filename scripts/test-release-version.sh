#!/bin/bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
validator="$script_dir/validate-release-version.sh"

expect_success() {
  "$validator" "$1" "$2" >/dev/null
}

expect_failure() {
  if "$validator" "$1" "$2" >/dev/null 2>&1; then
    echo "expected rejection: version=$1 latest=$2" >&2
    exit 1
  fi
}

expect_success 3.0.0 v2.999.999
expect_success 3.1.0 v3.0.999
test "$("$validator" 3.10.2 "" | grep '^BUILD_NUMBER=')" = BUILD_NUMBER=3010002
expect_failure 2.2.1 v2.2.0
expect_failure 3.1.1 v3.1.1
expect_failure 3.1.0 v3.1.1
expect_failure v3.2.0 v3.1.1
expect_failure 3.2 v3.1.1
expect_failure 3.02.0 v3.1.1
expect_failure 3.1000.0 v3.1.1

echo "release version validation tests passed"
