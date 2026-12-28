# Atlas Investing

Личный помощник владельца с веб-приложением и Telegram Mini App. Оба интерфейса обращаются к одному API. В этом профиле бот присылает уведомления и ссылки на материалы.

| Каталог | Содержимое |
| --- | --- |
| [client/](client/README.md) | React, TypeScript, Vite, Nginx и браузерные тесты |
| [server/](server/README.md) | Исходники C17, заголовки SDK, зависимости, миграции, сборка, Docker, тесты, сценарии и документация сервера |

[Контракт HTTP API](server/docs/server.md) · [Отчёт по серверу](server/artifacts/release/server-stage1.md) · [Отчёт по клиенту](client/artifacts/release/client-stage2.md)

## Совместный запуск

Команды выполняются из корня репозитория в Linux или Ubuntu под WSL с Docker Compose версии 2.24.4 или новее. Корневой [compose.yaml](compose.yaml) объединяет [сервисы API](server/compose.yaml) и [клиент](client/compose.yaml) в демонстрационный проект `atlas-server-demo`.

```sh
docker compose --env-file /dev/null build api emulator web
docker compose --env-file /dev/null up --no-build -d --wait
curl -fsS http://127.0.0.1:18080/health/ready
```

[Локальный сайт](http://127.0.0.1:18081/) покажет экран входа. У демопрофиля вымышленные ID. Проверить работу после входа можно через `make test-client` с одноразовыми тестовыми подписями. Остановить демопроект с сохранением данных можно командой `docker compose --env-file /dev/null down`.

Для [частной установки](client/README.md#частная-установка) используются отдельный файл настроек вне Git и [server/private.yaml](server/private.yaml). Демопрофиль не требует личных ключей. Не запускайте прежнего бота и сервер уведомлений с одним токеном.

## Личный Atlas на этом компьютере

Для входа через личный чат с ботом задайте `ATLAS_TELEGRAM_CODE_LOGIN=true` в [частной конфигурации](server/docs/server.md#вход-по-коду-из-telegram). Ниже используется путь `~/.config/atlas-server/private.env` в Linux. Запускайте команды из корня проекта в Ubuntu. Если локальные порты заняты демоверсией, сначала остановите её командой `docker compose --env-file /dev/null stop`.

```sh
docker compose --env-file "$HOME/.config/atlas-server/private.env" -f server/compose.yaml -f server/private.yaml -f client/compose.yaml up -d --no-build --wait
```

Для повторного запуска готовой установки из PowerShell можно оставить открытой сессию WSL на время работы базы. Команда завершается при остановке контейнера БД.

```powershell
wsl.exe -d Ubuntu --exec sh -c 'docker compose --env-file "$HOME/.config/atlas-server/private.env" -f server/compose.yaml -f server/private.yaml -f client/compose.yaml up -d --no-build --wait && exec docker wait atlas-server-private-db-1'
```

Откройте [Atlas](http://127.0.0.1:18081/), нажмите «Получить код в Telegram» и введите восемь цифр в той же вкладке. Для входа по коду доступ к публичному домену и настройка Login Widget не требуются.

## Сборка и проверки

Корневой [Makefile](Makefile) передаёт серверные команды в [server/Makefile](server/Makefile). Например, `make test-server` и `make -C server test-server` запускают одну проверку. На Windows серверные цели GNU Make используют Ubuntu в WSL. На Linux для нативной сборки C нужны зависимости из [инструкции сервера](server/docs/server.md). Для клиента нужны Node.js 24 и зависимости из `npm ci --prefix client`.

| Из корня | Назначение |
| --- | --- |
| `make bootstrap`, затем `make server` | Подготовка libchttpx и сборка API |
| `make client` | Проверка TypeScript и сборка в `client/dist/` |
| `make test-server` | Изолированные тесты API и частного профиля |
| `make test-client` | Сквозные сценарии Playwright с сервером и отдельной БД |
| `make release-check` | Сборка и регрессия предыдущей поставки Telegram в Docker |

## Переход со старой структуры

Команды для отдельных серверных скриптов выполняются из `server/`. Например, из корня используйте `sh server/tests/server.sh` или сначала перейдите в каталог командой `cd server`. Контекст Docker для сервера — `server/`, для клиента — `client/`.

У API собственные [миграции](server/migrations/api/apply.sql) и БД `atlas_server`. У [предыдущей поставки Telegram](server/README.md#предыдущая-поставка-с-управлением-из-чата) сохранились проект Compose `atlas`, [отдельная конфигурация](server/compose.legacy.yaml), [схема БД](server/migrations/telegram/apply.sql) и локальные настройки в `server/.env`. Для прежних команд Docker из корня укажите `docker compose --env-file server/.env -f server/compose.legacy.yaml` перед именем действия. В новом клоне используйте [образец](server/.env.example). Перенос каталогов не требует переноса данных между базами.
