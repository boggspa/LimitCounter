#!/usr/bin/env bash
# Thin shim kept for muscle memory and existing references. The suite is
# declared in scripts/test_suites.sh and run by scripts/run_tests.sh.
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run_tests.sh" "local_notification_delivery"
