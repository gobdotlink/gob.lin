#!/bin/bash
set -euo pipefail
exec bash "$(dirname "$0")/checks/run-app-check.sh" dictation-session "$@"
