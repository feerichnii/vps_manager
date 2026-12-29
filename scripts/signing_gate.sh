#!/bin/sh
# Release signing gate. Personal ad-hoc installs do not use this script.
# Distribution (Developer ID + notarization) fails closed when credentials are absent.
# Secret values are never printed.
set -eu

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
if [ "${KEYCHAIN_ACCESS_MIGRATION_ACK:-}" != "yes" ]; then
  echo "нет KEYCHAIN_ACCESS_MIGRATION_ACK=yes (решение владельца о переходе Keychain ACL)" >&2
  missing=1
fi
if [ "$missing" -ne 0 ]; then
  echo "подпись распространения заблокирована: нет credentials или подтверждённой миграции Keychain ACL" >&2
  exit 1
fi
echo "credentials и подтверждение миграции Keychain ACL заданы"
