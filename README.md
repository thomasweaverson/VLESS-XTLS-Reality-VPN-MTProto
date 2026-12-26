# Ахтунг
# Скрипт предназначен для личного пользования. Это форк [VaniaHilkovets VLESS-XTLS-Reality-VPN](https://github.com/VaniaHilkovets/VLESS-XTLS-Reality-VPN)
# По сути это эксперимент по изучению горизонтов vibe-кодинга
# Скрипт пока что не проверялся мной и никому не советую этого делать


# VLESS + XTLS-Reality VPN + Telegram MTProto Proxy

Единый Bash-скрипт для автоматической установки и обслуживания на одном VPS двух независимых сервисов:

1. **VLESS + XTLS-Reality** (Xray-core) — современный VPN, устойчивый к фильтрации.
2. **Telegram MTProto Proxy** — официальный Telegram MTProxy, собранный из исходников TelegramMessenger/MTProxy.

Скрипт идемпотентен: при повторном запуске он определяет текущее состояние сервера, не переустанавливает сервисы, не меняет существующие ключи и секреты, показывает актуальные ссылки подключения и открывает интерактивное меню управления.

---

## Возможности

- **Чистый VPS → готовая инфраструктура** за один запуск.
- **Автоопределение состояния**:
  - нет ничего — устанавливаются VPN и MTProto;
  - установлен только VPN — ставится только MTProto;
  - установлен только MTProto — ставится только VPN;
  - установлены оба — проверка, ссылки и меню без переустановки.
- **VLESS + REALITY**:
  - Xray-core, Reality, flow `xtls-rprx-vision`;
  - UFW, Fail2Ban, BBR/sysctl, unattended-upgrades;
  - порт 443, а при занятости — автоматический свободный порт;
  - ссылка `vless://...`, QR-код, сохранение параметров в `/root/.vless-state`.
- **Telegram MTProto**:
  - официальный MTProxy из `https://github.com/TelegramMessenger/MTProxy`;
  - Random Padding (по умолчанию) и возможность включить Fake TLS (`-D`);
  - отдельный системный пользователь `mtproxy`;
  - systemd-сервис с автозапуском и перезапуском при сбое;
  - официальные `proxy-secret` и `proxy-multi.conf`;
  - ежедневное автоматическое обновление конфигурации Telegram через systemd timer;
  - статистика только на `127.0.0.1` (порт 8888 по умолчанию);
  - ссылки `tg://proxy?...` и `https://t.me/proxy?...`, QR-код;
  - смена порта, ротация секрета, обновление бинарника с откатом, тег `@MTProxybot`.
- **Безопасность**:
  - права `600` на конфиги, state/env и info-файлы с секретами;
  - `proxy-secret` и `proxy-multi.conf` — `640 root:mtproxy`;
  - секреты не пишутся в `setup.log`;
  - старые временные файлы и логи не накапливаются.
- **Контроль дискового пространства**:
  - journald ограничен (100 MB, хранение 14 дней);
  - `logrotate` для `/root/setup.log` (1 MB × 3 архива);
  - временные каталоги сборки удаляются после установки/обновления.
- **Диагностика**: отдельный пункт меню с проверкой бинарников, конфигов, systemd, портов, firewall, статистики, таймера и логов.

---

## Поддерживаемые ОС и требования

- **ОС**: Debian / Ubuntu (проверено по логике установщика: Debian 12, Ubuntu 22.04/24.04).
- **Архитектура**: для сборки официального MTProxy требуется `x86_64` (amd64). VPN может работать и на других архитектурах, но полная установка MTProto рассчитана на x86_64.
- **Доступ**: root (`sudo`), systemd, `apt-get`, исходящий интернет (GitHub, Telegram, Xray).
- **VPS**: 1 vCPU, 1–2 GB RAM, 10+ GB диска, публичный IPv4.
- **Порты**:
  - SSH: TCP 22 (UFW открывает 22/tcp);
  - VPN: TCP 443 (или следующий свободный порт, если 443 занят);
  - MTProto: TCP 8443 (если занят — следующий свободный, например 8444);
  - статистика MTProto: TCP 8888 на `127.0.0.1` (только localhost, наружу не открывается).
- Скрипт использует только TCP для VPN и MTProto. UDP-правила не требуются.

---

## Установка

Подключитесь к VPS по SSH и выполните:

```bash
curl -L https://raw.githubusercontent.com/thomasweaverson/VLESS-XTLS-Reality-VPN-MTProto/main/vpn.sh -o vpn.sh
chmod +x vpn.sh
sudo bash vpn.sh
```

При первом запуске скрипт:

1. Проверит root, ОС, systemd.
2. Установит зависимости.
3. Настроит ограничения логов.
4. Установит VPN (если его нет) и MTProto (если его нет).
5. Создаст systemd-сервисы и включит автозапуск.
6. Проверит порты и health-check.
7. Покажет обе ссылки подключения и меню управления.

Повторный запуск:

```bash
sudo bash vpn.sh
```

не переустанавливает сервисы и не меняет ключи/секреты. Если сервис остановлен, скрипт сообщит об этом и предложит запустить. Если конфигурация повреждена или отсутствует, будет предложено восстановление из сохранённых данных (VPN — с сохранением ключей; MTProto — с сохранением секрета и порта, если они целы).

---

## Главное меню

```text
1.  Show all connection links
2.  Restart VPN
3.  Restart MTProto
4.  Restart all services
5.  Stop VPN
6.  Stop MTProto
7.  Stop all services
8.  Start VPN
9.  Start MTProto
10. Start all services
11. VPN status
12. MTProto status
13. Server diagnostics
14. Change MTProto port
15. Regenerate MTProto secret
16. Update MTProto
17. Update Telegram proxy configuration
18. Reinstall VPN
19. Reinstall MTProto
20. Uninstall VPN
21. Uninstall MTProto
22. Uninstall everything
23. Toggle MTProto Fake TLS
24. Regenerate VPN keys
25. Change VPN port
26. Set MTProxybot tag
0.  Exit
```

В шапке меню всегда отображаются статусы сервисов и актуальные ссылки. Ссылки формируются заново из сохранённых конфигураций, а не из памяти процесса. Пункт `1` дополнительно обновляет публичный IP и выводит обе ссылки.

---

## Использование ссылок

### VPN (VLESS + REALITY)

Ссылка имеет вид:

```text
vless://UUID@SERVER_IP:PORT?encryption=none&security=reality&sni=...&fp=chrome&pbk=...&sid=...&type=tcp&flow=xtls-rprx-vision&headerType=none#MyVPN
```

Импортируйте её в **Hiddify** (или другой VLESS/Reality-клиент):

| Платформа | Приложение |
| --- | --- |
| Windows | Hiddify (Microsoft Store) |
| Android | Hiddify (Google Play) |
| iOS / iPadOS | Hiddify (App Store) |

### Telegram MTProto

Скрипт выводит две ссылки:

```text
tg://proxy?server=SERVER_IP&port=PORT&secret=SECRET
https://t.me/proxy?server=SERVER_IP&port=PORT&secret=SECRET
```

`SECRET` в ссылке:

- по умолчанию — `dd<32 hex>` (Random Padding);
- при включённом Fake TLS — `ee<32 hex><hex-домена>`.

Способы подключения:

1. **Android**: откройте ссылку `tg://proxy?...` на устройстве или в Telegram: *Settings → Data and Storage → Proxy Settings → Add Proxy*; вставьте сервер, порт и секрет (ссылку можно отправить себе в Saved Messages и открыть).
2. **iOS**: откройте `tg://proxy?...` или *Settings → Data and Storage → Proxy → Add Proxy*; укажите сервер, порт, секрет.
3. **Windows / macOS (Telegram Desktop)**: откройте ссылку `https://t.me/proxy?...` в браузере (кнопка подтверждения в Telegram) или *Settings → Advanced → Connection Type → Use Proxy*.
4. **macOS (Telegram for macOS)**: *Settings → Data and Storage → Use Proxy*.
5. Можно отсканировать QR-код, который выводится после установки.

### Тег @MTProxybot (необязательно)

1. Напишите боту `@MTProxybot` команду `/newproxy`.
2. Передайте ему IP и порт прокси.
3. Получите тег из 32 hex-символов.
4. В меню выберите `26. Set MTProxybot tag` и вставьте тег.

Тег сохраняется в конфигурации и передаётся MTProxy через `-P`. Без тега прокси работает, но статистика/монетизация в боте недоступны.

### Fake TLS

Пункт `23. Toggle MTProto Fake TLS` включает/выключает TLS-эмуляцию (`-D domain`) и меняет формат секрета в ссылке. После включения/выключения старая ссылка становится недействительной — используйте новую. В режиме Fake TLS workers автоматически отключаются (рекомендация официального MTProxy для корректной replay-защиты).

---

## Управление VPN

- **Порт**: по умолчанию 443. Если порт занят другим процессом, выбирается свободный из диапазона 47000–60000. Изменить порт можно пунктом `25` (с проверкой занятости, обновлением firewall и откатом при ошибке).
- **Ключи**: пункт `24` перегенерирует UUID и Reality-ключи. Старые VPN-ссылки перестанут работать.
- **Reinstall VPN** (пункт `18`) удаляет и заново устанавливает только VPN, не затрагивая MTProto; генерируются новые ключи.
- **Uninstall VPN** (пункт `20`) удаляет Xray, VPN-конфиг, ключи, UFW-правило `VLESS-Reality`. MTProto не затрагивается.
- Сервис: `xray.service`, включён автозапуск, `Restart=always`.

---

## Управление MTProto

- **Порт**: по умолчанию 8443; при занятости выбирается следующий свободный (8444…9000, затем случайный высокий). Порт сохраняется в `/etc/mtproto/mtproto.env`. Пункт `14` меняет порт с проверкой конфликтов (VPN, stats, занятость), добавлением нового UFW-правила, перезапуском и откатом при ошибке.
- **Секрет**: 16 случайных байт (`openssl rand -hex 16`), генерируются только при установке/явной ротации. Пункт `15` создаёт новый секрет с подтверждением: старая конфигурация сохраняется до успешной проверки нового сервиса, при ошибке выполняется откат. Старая ссылка после успешной ротации недействительна.
- **Обновление бинарника** (пункт `16`): клонирование официального репозитория, сборка, проверка бинарника (`--help`), сохранение предыдущего в `/usr/local/bin/mtproto-proxy.prev`, замена, перезапуск и health-check. При неудаче — автоматический откат.
- **Обновление конфигурации Telegram** (пункт `17`): загрузка `proxy-secret` и `proxy-multi.conf` во временные файлы, валидация, атомарная замена, перезапуск сервиса и проверка. При ошибке старые файлы сохраняются.
- **Reinstall MTProto** (пункт `19`): пересборка/переустановка компонентов; существующие секрет и порт сохраняются, если текущий конфиг валиден.
- **Uninstall MTProto** (пункт `21`): удаление сервиса, таймера, бинарника, конфигов, секрета, UFW-правил, системного пользователя. VPN не затрагивается.
- **Uninstall everything** (пункт `22`): удаление обоих сервисов и общих настроек, созданных скриптом.
- Workers: по умолчанию `-M 1`. Можно изменить `MTPROTO_WORKERS` в `/etc/mtproto/mtproto.env` (0–64) и применить через `19. Reinstall MTProto` (секрет/порт сохранятся). Для Fake TLS workers отключаются принудительно.

---

## Обновления и автозапуск

- VPN: `xray.service`, `Restart=always`, `LimitNOFILE=65535`, автозапуск через `systemctl enable`.
- MTProto: `mtproto-proxy.service`, `Restart=always`, `RestartSec=3`, запуск от пользователя `mtproxy`, автозапуск через `systemctl enable`.
- Ежедневное обновление конфигурации Telegram:
  - `mtproto-config-update.timer` — каждый день в 04:30 + случайная задержка до 30 минут, `Persistent=true`;
  - `mtproto-config-update.service` — oneshot, запускает `/usr/local/sbin/mtproto-update-config`.
- Проверить таймер:

```bash
systemctl list-timers mtproto-config-update.timer
systemctl status mtproto-config-update.timer
```

- Ручной запуск обновления конфигурации: пункт `17` или

```bash
sudo /usr/local/sbin/mtproto-update-config
```

---

## Расположение файлов

| Назначение | Путь |
| --- | --- |
| Основной скрипт | `vpn.sh` (запускать из любого каталога) |
| Конфиг Xray | `/usr/local/etc/xray/config.json` (600) |
| VPN state (ключи, UUID, порт) | `/root/.vless-state` (600) |
| VPN info-файл | `/root/vpn-info.txt` (600) |
| Бинарник Xray | `/usr/local/bin/xray` |
| Systemd unit Xray | `/etc/systemd/system/xray.service` + drop-in `/etc/systemd/system/xray.service.d/override.conf` |
| Бинарник MTProxy | `/usr/local/bin/mtproto-proxy`, предыдущий — `/usr/local/bin/mtproto-proxy.prev` |
| Конфиг MTProto (секрет, порт, режим) | `/etc/mtproto/mtproto.env` (600, каталог 700) |
| Официальные файлы Telegram | `/var/lib/mtproto/proxy-secret`, `/var/lib/mtproto/proxy-multi.conf` (640 `root:mtproxy`) |
| MTProto info-файл | `/root/mtproto-info.txt` (600) |
| Systemd unit MTProto | `/etc/systemd/system/mtproto-proxy.service` (600) |
| Таймер/сервис обновления конфигурации | `/etc/systemd/system/mtproto-config-update.{timer,service}` |
| Скрипт обновления конфигурации | `/usr/local/sbin/mtproto-update-config` |
| Лог установщика | `/root/setup.log` (600, ротация logrotate) |
| Ограничения journald | `/etc/systemd/journald.conf.d/50-vpn-mtproto.conf` |
| Ротация setup.log | `/etc/logrotate.d/vpn-mtproto-setup` |

---

## Firewall

- Используется UFW.
- Открываются только необходимые TCP-порты:
  - `22/tcp` — SSH (комментарий `SSH`);
  - порт VPN (комментарий `VLESS-Reality`);
  - порт MTProto (комментарий `MTProto`).
- При смене порта новые правила добавляются до перезапуска, старые удаляются только после успешного health-check; при ошибке выполняется откат.
- Статистика MTProto (`-p 8888 --http-stats`) слушает только `127.0.0.1` и наружу не открывается.
- UDP-порты не используются и не открываются.

Проверить:

```bash
sudo ufw status numbered
sudo ss -ltnp
```

---

## Диагностика

Пункт `13. Server diagnostics` проверяет:

- ОС, архитектуру, systemd, UFW, публичный IP, место на диске;
- VPN: бинарник, конфиг и его права, `xray -test`, state, сервис, автозапуск, порт, UFW;
- MTProto: бинарник, env и права, валидность состояния, официальные файлы, сервис, автозапуск, порт, локальную статистику, UFW, таймер, helper;
- логи: journald limits, logrotate, использование journald, остатки временных каталогов.

Для каждой ошибки выводится подсказка по исправлению. Быстрые команды:

```bash
sudo systemctl status xray
sudo systemctl status mtproto-proxy
sudo journalctl -u xray -n 50 --no-pager
sudo journalctl -u mtproto-proxy -n 50 --no-pager
sudo curl -s http://127.0.0.1:8888/stats | head
```

---

## Логи и очистка VPS

- Xray пишет только warning-логи в journald, access-log отключён.
- MTProxy пишет в journald (stderr) без секретов.
- journald ограничен:
  - `SystemMaxUse=100M`;
  - `SystemKeepFree=200M`;
  - `SystemMaxFileSize=20M`;
  - `MaxRetentionSec=14day`;
  - `RuntimeMaxUse=20M`.
- `/root/setup.log` ротируется через logrotate: размер 1 MB, 3 архива, сжатие, хранение 14 дней; при превышении 5 MB лог усекается.
- Секреты и ссылки подключения не записываются в `setup.log`.
- После сборки MTProxy временный каталог `/tmp/mtproto-build.*` удаляется; резервные копии конфигов при обновлении удаляются после успешной проверки.
- Хранится только один предыдущий бинарник MTProxy (`mtproto-proxy.prev`) для отката.
- Агрессивная очистка системы (`apt autoremove`, удаление чужих данных) не выполняется.

---

## Безопасность (важные замечания)

- Для MTProxy официальный бинарник принимает клиентский секрет только аргументом `-S`. Скрипт не хранит секрет в unit-файле: он находится в `/etc/mtproto/mtproto.env` (600), а unit использует `${MTPROTO_SECRET}` из `EnvironmentFile`. Однако процесс `mtproto-proxy` всё равно получает секрет в командной строке — это ограничение официальной реализации MTProxy; доступ к `/proc` должен быть ограничен (root-only VPS).
- `proxy-secret` и `proxy-multi.conf` доступны только `root` и группе `mtproxy`.
- Все info-файлы и конфиги с ключами имеют права `600`.
- MTProto работает от непривилегированного системного пользователя `mtproxy` с hardening-опциями systemd (`NoNewPrivileges`, `ProtectSystem=strict`, `PrivateTmp`, `ProtectHome`, `RestrictAddressFamilies`).
- Не публикуйте содержимое `/root/vpn-info.txt`, `/root/mtproto-info.txt`, `/root/.vless-state`, `/etc/mtproto/mtproto.env` и не коммитьте их в Git.

---

## Полезные команды

```bash
# Перезапуск сервисов
sudo systemctl restart xray
sudo systemctl restart mtproto-proxy

# Логи
sudo journalctl -u xray -f
sudo journalctl -u mtproto-proxy -f

# Проверить порты
sudo ss -ltnp | grep -E ':(443|8443|8888)\b'

# Статистика MTProto только с localhost
sudo curl -s http://127.0.0.1:8888/stats

# Обновить конфигурацию Telegram вручную
sudo /usr/local/sbin/mtproto-update-config

# Проверить таймер
systemctl list-timers mtproto-config-update.timer
```

---

## Ограничения и примечания

- Скрипт ориентирован на Debian/Ubuntu с systemd и UFW.
- Сборка MTProxy выполняется из официального репозитория TelegramMessenger/MTProxy; для неё нужны `git`, `build-essential`, `libssl-dev`, `zlib1g-dev`.
- При недоступности GitHub/Telegram установка или обновление завершатся ошибкой без повреждения уже работающих сервисов (для обновлений предусмотрен откат/сохранение старых файлов).
- Для Fake TLS домен должен резолвиться с VPS; по умолчанию предлагается `www.cloudflare.com`, можно указать свой.
- Регистрация прокси в `@MTProxybot` необязательна и выполняется пользователем вручную.
