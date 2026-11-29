# Требования к серверу

## Обязательно

- Linux (мониторинг рассчитан на `/proc`; на других системах подключение и терминал работают, метрики — нет).
- OpenSSH-сервер с входом по ключу (`PubkeyAuthentication yes`).
- Современные алгоритмы: `curve25519-sha256` или ECDH, `ssh-ed25519` или ECDSA для ключа хоста, `aes128/256-gcm` или `chacha20-poly1305`. Для старых серверов включите «Режим совместимости» в настройках сервера (понижает безопасность, см. [THREAT_MODEL.md](THREAT_MODEL.md)).
- POSIX-оболочка `sh` и утилиты `cat`, `grep`, `awk`, `head`, `df`.

## Типы SSH-ключей

Ed25519 поддерживается полностью. RSA работает только в режиме совместимости (SHA-1 `ssh-rsa`). Ключи ECDSA в формате OpenSSH — см. CHANGELOG.

## Для дополнительных возможностей

| Возможность | Что нужно |
|---|---|
| Docker | команда `docker` и права на сокет (группа `docker`) или `sudo -n` без пароля |
| Службы systemd | `systemctl`; управление службами — root или `sudo -n` |
| Журналы | `journalctl`; чтение без sudo доступно участникам групп `adm` или `systemd-journal` |
| Отключение входа по паролю | root или `sudo -n` без пароля, `sshd`, доступный в `PATH` или `/usr/sbin/sshd`, `systemctl reload ssh/sshd` или `service ssh/sshd reload`, `sshd -T` |
| Установка ключа | запись в `~/.ssh/authorized_keys` |

## Что меняет приложение на сервере

- `~/.ssh/authorized_keys` — добавление и удаление ключей, установленных из приложения.
- По явному подтверждению: `/etc/ssh/sshd_config` или `/etc/ssh/sshd_config.d/00-vpsmanager.conf`; резервные копии `/etc/ssh/sshd_config.vpsmanager-*.bak` (хранятся последние 3). Порядок восстановления: [RECOVERY.md](RECOVERY.md).
- Остальное — только чтение.
