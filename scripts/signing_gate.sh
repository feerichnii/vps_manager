#!/bin/sh
# Optional release signing gate.
# Default mode (personal ad-hoc install): skip checks and succeed.
# Distribution mode: set RELEASE_DISTRIBUTION=1 and the script fails closed
# until Developer ID/notary credentials are provided.
# Secret values are never printed.
set -eu

if [ "${RELEASE_DISTRIBUTION:-0}" != "1" ]; then
  echo "release signing gate: skip (personal ad-hoc mode)"
  exit 0
fi

missing=0
if [ -z "${DEVELOPER_ID_APPLICATION:-}" ]; then
  echo "нет DEVELOPER_ID_APPLICATION" >&2
  missing=1
fi
if [ -z "${APPLE_TEAM_ID:-}" ]; then
  echo "нет APPLE_TEAM_ID" >&2
  missing=1
fi
if [ -z "${NOTARY_KEYCHAIN_PROFILE:-}" ] && [ -z "${NOTARY_API_KEY:-}" ]; then
  echo "нет NOTARY_KEYCHAIN_PROFILE или NOTARY_API_KEY" >&2
  missing=1
fi
if [ "$missing" -ne 0 ]; then
  echo "подпись распространения заблокирована: нет credentials" >&2
  exit 1
fi
echo "credentials для подписи распространения заданы"
