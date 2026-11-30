# server/ — rulesd

`rulesd` — утилита на Go для ingress и egress VPS. Управляет mihomo: правила по домену и CIDR, выходы `direct` / `egress` / `proxy`, связи между узлами через `ssh -L`, применение с проверкой конфига и откатом.

Приложение вызывает её по SSH: `sudo -n rulesd <команда> --json`. Ответ — один JSON-объект; ошибки — `{"error": {"code", "message", "detail"}}` с ненулевым кодом выхода.

Этот README заменяет прежний README проекта route_to_hell, который описывал web UI и роли из конфига.

## Сборка и тесты

- `make server` из корня репозитория (нужен Go). Бинарники попадают в бандл приложения.
- `go test ./...` в `server/`; интеграционный тест связей требует `sshd` на localhost.

## Где что лежит

- `cmd/rulesd` — точка входа.
- `internal/cli` — команды и контракт JSON (`api: 1`). Эталонные ответы в `internal/cli/testdata` читают и Go-тесты, и `RulesdContractTests` в приложении.
- `internal/units` — systemd-юниты (`selfvpn-mihomo`, `selfvpn-link@`).
- `docs/plan.md` — исторический план переноса из route_to_hell, не описывает текущее состояние.

Архитектура и угрозы: [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md), [docs/THREAT_MODEL.md](../docs/THREAT_MODEL.md). Восстановление: [docs/RECOVERY.md](../docs/RECOVERY.md).

## Известное состояние

- `rulesd` — только CLI с JSON. Веб-интерфейса и сетевых портов управления нет; команды без подкоманды завершаются с кодом использования (`2`).
