# VPS Manager

Нативное macOS-приложение (SwiftUI) для управления несколькими VPS:

- добавление сервера по паролю с автоматической установкой SSH-ключа (дальше вход только по ключу);
- менеджер SSH-ключей (приватные ключи хранятся в Keychain);
- чтение того, что уже есть в macOS (только чтение): ключи из `~/.ssh` с отпечатками и импортом, ключи ssh-agent, `known_hosts` (серверы с уже известным ключом не требуют подтверждения), хосты из `~/.ssh/config` в мастере добавления сервера, passphrase из связки ключей macOS (`ssh-add --apple-use-keychain`);
- интерактивный терминал с логированием сессий;
- сниппеты команд и запуск на нескольких серверах;
- мониторинг (CPU, RAM, диск, сеть, uptime, Docker, systemd) с уведомлениями macOS, пока приложение запущено.

## Стек

SwiftUI + SwiftData, [Citadel](https://github.com/orlandos-nl/Citadel) (SSH), [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (терминал), Swift Charts.
Требуется macOS 15+ и Xcode 16+.

## Сборка

```sh
brew install xcodegen
make build   # xcodegen generate + xcodebuild
make test
make run
```

`VPSManager.xcodeproj` генерируется из `project.yml` и в git не хранится.

## Замечания

- Приложение не sandboxed (личное использование): читает `~/.ssh`, держит долгие SSH-соединения.
- Приватные ключи лежат в Keychain (login). Сборка подписывается ad-hoc, поэтому после каждой пересборки macOS может заново спросить доступ к элементам Keychain.
- Мониторинг рассчитан на Linux-серверы (`/proc`, `df`, опционально `docker` и `systemctl`).
