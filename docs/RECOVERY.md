# Восстановление доступа

## Если после отключения входа по паролю пропал доступ

Каждая операция получает ID (UUID). Ход операции:

1. Блокировка `/var/lib/vpsmanager/hardening/.lock`: вторая операция получает отказ «уже идёт другая операция» и ничего не меняет.
2. Снимок в каталоге операции `/var/lib/vpsmanager/hardening/<ID>/` (права `0700`, только root): `sshd_config` и `dropin` копируются с правами и владельцем; если drop-in `00-vpsmanager.conf` не существовал, вместо копии лежит флаг `dropin.absent`.
3. Атомарная замена файла, `sshd -t`, проверка действующих значений `sshd -T -C` для вашего фактического подключения.
4. До перезагрузки sshd ставится таймер отката (`systemd-run`, юнит `vpsmanager-hardening-<ID>`, или фоновый процесс через `setsid`). Через 2 минуты он вернёт снимок, если операция не подтверждена. Таймер переживает обрыв SSH.
5. Перезагрузка sshd, затем приложение проверяет вход по ключу отдельным соединением и подтверждает операцию (`committed`). Если проверка не прошла, приложение возвращает снимок само.

Итог операции виден по файлам в её каталоге: `committed` — подтверждена, `restored` — возвращён снимок, `recovery_required` — автоматический откат не удался, нужен ручной.

Если вы всё же потеряли доступ, сначала подождите 2–3 минуты: таймер вернёт конфигурацию сам. Если доступ не вернулся, используйте консоль хостинга (VNC/serial/«rescue»-режим) и войдите под root.

### Ручной откат по ID операции

```sh
ls -1t /var/lib/vpsmanager/hardening/          # последние операции, новые сверху
cat /var/lib/vpsmanager/hardening/.lock/op     # ID незавершённой операции, если она есть
OP=/var/lib/vpsmanager/hardening/<ID>
ls "$OP"                                       # committed / restored / recovery_required
cp -p "$OP/sshd_config" /etc/ssh/sshd_config
if [ -f "$OP/dropin.absent" ]; then
  rm -f /etc/ssh/sshd_config.d/00-vpsmanager.conf
else
  cp -p "$OP/dropin" /etc/ssh/sshd_config.d/00-vpsmanager.conf
fi
sshd -t && (systemctl reload ssh || systemctl reload sshd)
touch "$OP/decided" "$OP/restored"             # чтобы таймер не делал ничего поверх
rm -rf /var/lib/vpsmanager/hardening/.lock     # снять блокировку
```

Блокировка остаётся, если операция закончилась `recovery_required` или процесс оборвался до установки таймера: новая операция не начнётся, пока вы не проверите конфигурацию и не удалите `.lock`.

### Резервные копии

Дополнительно перед изменением создаётся `/etc/ssh/sshd_config.vpsmanager-ГГГГММДДЧЧММСС.bak`; хранятся три последние, как и три последних завершённых каталога операций. Посмотреть:

```sh
ls -1 /etc/ssh/sshd_config.vpsmanager-*.bak
```

Если в `sshd_config` есть строка `Include /etc/ssh/sshd_config.d/*.conf`, приложение пишет настройки в drop-in `00-vpsmanager.conf`, иначе — блоком между строками `# vpsmanager-hardening begin` и `# vpsmanager-hardening end` в начале `sshd_config`. Существовавший до операции drop-in при откате возвращается побайтно, а не удаляется.

Вместо `systemctl` на старых системах используйте `service ssh reload` или `service sshd reload`.

### Проверка

```sh
sshd -T -C user=ИМЯ,host=localhost,addr=127.0.0.1 | grep -Ei 'passwordauthentication|kbdinteractive|permitrootlogin'
```

Показываются действующие значения с учётом drop-in файлов и блоков `Match`.

## Если сервер сообщает о смене ключа хоста

Приложение откажется подключаться и покажет ошибку. Если сервер переустанавливали, откройте настройки сервера и нажмите «Сбросить host key…», затем подтвердите новый отпечаток после сверки его другим способом (например, в консоли хостинга: `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`). Если сервер не менялся, это может быть подмена: не подтверждайте.

## Если Keychain потерял ключ

Приватные ключи хранятся только в Keychain. Если ключ потерян, зайдите на сервер другим способом (консоль хостинга, другой ключ), сгенерируйте новый ключ в приложении и установите его.

## Если цепочка сломалась

Сначала «Установить / обновить» в разделе «Цепочка»: все шаги идемпотентны, повтор чинит недостающее. Без приложения, на сервере под root:

```sh
rulesd status --json                 # mihomo, связи, группы, кто сейчас активен
rulesd doctor --json                 # проверки окружения
journalctl -u selfvpn-mihomo -n 100
journalctl -u 'selfvpn-link@*' -n 100
rulesd history --json && rulesd rollback <id>   # вернуть прежние правила
systemctl stop selfvpn-mihomo 'selfvpn-link@*'  # остановить цепочку
rulesd uninstall --purge             # удалить всё, что ставил rulesd
```

Если туннель на Mac не поднимается из-за занятого порта: `lsof -nP -iTCP:1080 -sTCP:LISTEN` покажет, кто его держит; порт меняется в «Изменить цепочку».

## Если туннель-служба на Mac не отвечает или мешает

Служба туннеля (включается переключателем «Работать как служба» в разделе «Туннель для Surge») — это LaunchAgent `com.feerichnii.VPSManager.tunnel`. Она переживает закрытие приложения, поэтому остановить её одним выключателем в приложении может быть недостаточно, если приложение не запущено.

```sh
launchctl print gui/$(id -u)/com.feerichnii.VPSManager.tunnel     # состояние
tail -n 100 ~/Library/Logs/VPSManager/tunnel.log                  # причина, например отказ ключа
launchctl bootout gui/$(id -u)/com.feerichnii.VPSManager.tunnel   # остановить
rm ~/Library/LaunchAgents/com.feerichnii.VPSManager.tunnel.plist  # чтобы не вернулась при входе
```

Служба входит на ingress только по ключу из ssh-agent: если агент перезапущен без ключа, `ssh` в логе напишет `Permission denied`. Добавьте ключ (`ssh-add`) и перезапустите службу выключателем в приложении или командой `launchctl kickstart -k gui/$(id -u)/com.feerichnii.VPSManager.tunnel`.

## Если приложение не запускается или данные повреждены

Данные лежат в `~/Library/Application Support/VPSManager/`: база `VPSManager.store` (SwiftData), `migration.json`, `logs/`. До версии с этим каталогом база называлась `~/Library/Application Support/default.store` (общее имя по умолчанию для SwiftData). При первом запуске новой версии она копируется в `VPSManager.store`: снимок через `sqlite3_backup`, сверка числа серверов, ключей, цепочек и узлов, затем атомарное переименование. Старый файл не удаляется и не меняется, `migration.json` записывает, откуда и сколько перенесено. Чужой `default.store` (без таблиц `ZSERVER` и `ZSSHKEYRECORD`) не трогается.

Если базу открыть или перенести не удалось, вместо главного окна показывается экран восстановления; пустая база поверх данных не создаётся:

- «Повторить» — снова проверить и перенести (например, после освобождения места на диске);
- «Показать в Finder» — открыть каталог данных;
- «Открыть резервную копию…» — выбрать файл `.store` (из Time Machine или старый `default.store`). Текущий `VPSManager.store`, если он есть, переименовывается в `VPSManager.store.broken-<время>`, не удаляется.

Откат на предыдущую версию приложения: она снова откроет `default.store`, который остался на месте (изменения, сделанные после переноса, будут только в `VPSManager.store`). Чтобы начать с чистого состояния, закройте приложение и переименуйте `VPSManager.store` (вместе с `-wal` и `-shm`). Ключи в Keychain останутся, их можно будет выбрать заново.
