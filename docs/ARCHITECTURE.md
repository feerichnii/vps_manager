# Архитектура

SwiftUI-приложение для macOS 15+ без sandbox. Хранилище — SwiftData, секреты — Keychain, SSH — Citadel поверх форка swift-nio-ssh, терминал — SwiftTerm. Проект генерируется XcodeGen из `project.yml`.

## Слои

```mermaid
flowchart TD
    UI["Views (SwiftUI)"] --> Services["AppServices"]
    Services --> Pool["SSHConnectionPool (actor)"]
    Services --> Monitoring["MonitoringService"]
    Services --> Runner["CommandRunner"]
    Services --> Terminal["TerminalSession"]
    Services --> Keys["KeyManager / KeychainStore"]
    Services --> Prompts["HostKeyPromptCenter"]
    Monitoring --> Pool
    Runner --> Pool
    Terminal --> Pool
    Keys --> Pool
    Pool --> Conn["SSHConnection"]
    Conn --> Verifier["HostKeyVerifier"]
    Conn --> Citadel["Citadel / NIOSSH"]
    Verifier -->|"TOFU"| Prompts
    Verifier --> KnownHosts["SystemKnownHosts (~/.ssh/known_hosts)"]
    Terminal --> Logs["LogStore / SessionLogger"]
    Runner --> Logs
```

## Ключевые компоненты

- **`AppServices`** — корень зависимостей. Создаёт пул соединений, мониторинг, центр подтверждений host key, менеджер ключей и хранилище логов.
- **`SSHConnectionPool`** — актор: одно переиспользуемое соединение на сервер. Хранит поколение (`generation`) на сервер: результат попытки, начатой до `forget` (смена ключа, сброс host key, удаление), отбрасывается. Помнит отказ от host key, не засыпая пользователя повторами. Различает интерактивные вызовы и фоновые.
- **`SSHConnection`** — обёртка над клиентом Citadel: подключение с общим таймаутом (`HandshakeClock`, пауза на время вопроса пользователю), выполнение команд с лимитом вывода и таймаутом.
- **`HostKeyVerifier`** — проверка ключа сервера: закреплённый ключ (`Pin`: нет / корректный / повреждённый), записи `known_hosts`, иначе вопрос через `HostKeyPromptCenter`. Без `prompter` (фон) неподтверждённый ключ отклоняется.
- **`HostKeyPromptCenter`** — очередь вопросов о host key с дедупликацией, таймаутом и уведомлением, если окно закрыто.
- **`MonitoringService`** — периодический опрос метрик одним скриптом (`MetricsScript`), состояние по серверам, оповещения (`AlertCenter`). Работает только с уже подтверждёнными ключами.
- **`CommandRunner`** — запуск одной команды на нескольких серверах с журналом.
- **`TerminalSession`** — PTY поверх SSH, вывод в SwiftTerm и в `SessionLogger`.
- **`KeyManager`** — генерация, импорт, установка, ротация и отзыв ключей; `AuthorizedKeys` формирует серверные скрипты.
- **`PasswordAuthHardening`** — отключение входа по паролю с проверкой и откатом.
- **`LogStore` / `LogSettings` / `SecretMasker`** — файлы логов, политика хранения, маскирование секретов.

## Цепочка

```mermaid
flowchart LR
    ChainView --> Deployer["ChainDeployer"]
    ChainView --> Editor["RulesEditorView"]
    Menu["ChainMenuPanel"] --> Tunnel["TunnelService"]
    Deployer --> Store["ComponentStore"]
    Deployer --> Client["RulesdClient"]
    Deployer --> Uploader["RemoteUploader (SFTP)"]
    Editor --> Client
    Status["ChainStatusService"] --> Client
    Client --> Pool["SSHConnectionPool"]
    Uploader --> Pool
    Tunnel -->|"dedicatedConnection"| Pool
    Tunnel --> Engine["TunnelEngine (NIO, 127.0.0.1)"]
```

- **`server/`** — `rulesd` на Go: вся логика сервера (install, правила, рендер mihomo, связи, apply с откатом). Контракт — JSON (`api: 1`); эталонные ответы в `server/internal/cli/testdata` читают и Go-тесты, и `RulesdContractTests`.
- **`ComponentStore`** — `rulesd` из бандла (`make server` → `ServerBinaries/`, SHA-256 в `manifest.json`), `mihomo` скачивается и сверяется (`MihomoPin`).
- **`RulesdClient`** — типизированные вызовы `rulesd … --json` от root; входные данные — файлами по SFTP.
- **`ChainDeployer`** — установка узлов и связей по шагам с журналом; повтор безопасен.
- **`TunnelService` / `TunnelEngine`** — локальный SOCKS-порт для Surge, каждое соединение уходит `direct-tcpip` к mihomo на ingress; отдельное SSH-соединение на том же event loop, что и слушатель, проверка раз в 15 с, переподключение после ошибок, сна и смены сети, fail-closed.
- **`ChainStatusService`** — `rulesd status` и `diff` раз в 30 с, вердикт для строки меню, уведомления о падении связи и переключении egress.
- Модели `Chain` / `ChainNode` (SwiftData, только добавляющие изменения, миграция автоматическая), `PROXY_URL` — в Keychain.

## Инварианты data plane

- Направление каждого соединения задаёт правило `rules.yaml` (`egress`-группа, конкретный узел или `direct`) либо `default`. Прямой выход с ingress включается только явным `direct`.
- Группы `fallback` / `load-balance` в `mihomo` строятся только из `members`, объявленных в `node.yaml`. `DIRECT` в группу рендер не добавляет, поэтому при падении всех egress соединение завершается ошибкой, а не уходит напрямую.
- `rulesd apply` сначала проверяет конфиг `mihomo -t`, затем перезагружает сервис, при ошибке откатывает (`reload_failed_rolled_back`).
- Мак → ingress: SSH несёт только TCP, UDP через цепочку не проходит.
- Проверка «маршрут работает» (`TrafficProbe`) — отдельный HTTPS GET на `https://www.cloudflare.com/cdn-cgi/trace` через SOCKS, не пользовательский трафик. Она показывает внешний IP и задержку. Переключатель в настройках отключает запрос. Если у активного egress задан ожидаемый IP (`ChainNode.expectedEgressIP`, вводится вручную, потому что выход идёт через `PROXY_URL`), IP сверяется с ним. Несовпадение — ошибка в панели: проверка либо ушла не через этот egress, либо правило отправило её напрямую (тогда виден адрес ingress). Ошибки разделены: `unreachable` (запрос не дошёл через цепочку) и `probeUnavailable` (проверочный адрес не ответил).

## Пин mihomo

- Для каждой архитектуры в `MihomoPin.assets` закреплены тег, имя файла, URL, SHA-256 архива и SHA-256 распакованного бинарника (сейчас `v1.19.34`).
- Сначала читается локальный кэш и сверяется digest; GitHub нужен только при промахе. Актуальный узел узнаётся по digest установленных бинарников (`version.rulesd_sha256` / `mihomo_sha256`) до любой загрузки.
- Production-сборка без pin завершается ошибкой. Debug без pin может взять последний релиз GitHub.
- После загрузки digest файлов на сервере сверяется до `gunzip` и до `install`; `install` ещё раз сверяет digest до запуска бинарников.
- Обновление: `python3 scripts/pin_mihomo.py <tag>`, прогнать `testMihomoPinOnlyCoversTheExactTag` и `make test`.

## Потоки данных

1. Пользователь открывает сервер → `ServerDetailView` берёт `ServerConfig` (неизменяемый снимок модели SwiftData).
2. Любое действие вызывает `pool.run(...)` или `pool.connection(...)`.
3. Пул проверяет кэш, поколение и отказы, затем `SSHConnection.connect` с закреплённым ключом.
4. Новый host key после подтверждения попадает в SwiftData через `onHostKeyLearned`.

## Тесты

`VPSManagerTests` содержит модульные и интеграционные тесты. Интеграционные поднимают непривилегированный `sshd` на localhost (`LocalSSHD`), логика отключения пароля проверяется на настоящем скрипте с подставными `sshd`, `sudo` и `systemctl` в `PATH`. Запуск: `make test`.
