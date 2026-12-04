#!/bin/sh
set -eu
printf '%s' "$GATEWAY_YAML_B64" | base64 -d > /tmp/gateway.yaml
exec claude gateway --config /tmp/gateway.yaml
