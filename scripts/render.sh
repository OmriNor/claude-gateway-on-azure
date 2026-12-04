#!/usr/bin/env bash
# Usage: scripts/render.sh <template> <output>
# Replaces every @@VAR@@ with the value of environment variable VAR (fails if unset or empty).
set -euo pipefail
perl -pe '
  s/\@\@([A-Z0-9_]+)\@\@/
    (defined $ENV{$1} && length $ENV{$1}) ? $ENV{$1} : die "render: \$$1 is not set\n"
  /ge
' "$1" > "$2"
echo "rendered $1 -> $2"
