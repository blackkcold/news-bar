#!/usr/bin/env bash
# Read-only verification audit of stored research records.
#
# Runs from the repository root so `swift run` always builds the checkout this
# script lives in, and passes every argument through unchanged. The tool never
# writes to the records directory.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

exec swift run NewsBarAudit "$@"
