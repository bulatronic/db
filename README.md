# SQL Lab — стенд для подготовки к собеседованиям (PostgreSQL 18)

Тренажёр по темам, которые спрашивают на middle/middle+: индексы и `EXPLAIN`,
блокировки, транзакции и уровни изоляции, партиционирование, миграции без
простоя, оконные функции, `JOIN`, агрегаты, CTE и рекурсия.

- `TASKS.md` — задачи (сюда смотреть в первую очередь): 91 практическая задача
  в разделах A-I, 40 устных вопросов по PostgreSQL (раздел J) и 35 устных
  вопросов на стыке PHP и базы — ORM, N+1, PHP-FPM и соединения, транзакции в
  коде, миграции при rolling deploy, деньги/даты/UUID (раздел K).
- `ANSWERS.md` — решения с пояснениями. Не открывать, пока не решил сам.
  Исключение — приложение в самом конце файла: краткий разбор отличий
  MySQL/InnoDB для кругозора, спойлеров там нет.
- `sql/init/` — схема и генератор данных.

## Запуск

```bash
docker compose up -d
```

Init-скрипты из `sql/init/` выполняются автоматически при первом создании
volume (~1.5-2 минуты). Прогресс:

```bash
docker compose logs -f database
```

Готовность — по строке `=== SQL LAB готов ===`.

Пересоздать стенд с нуля (данные будут потеряны):

```bash
docker compose down -v && docker compose up -d
```

Перезалить данные в уже работающем контейнере (без пересоздания volume):

```bash
docker compose exec database psql -U admin -d test -f /sql/init/01_schema.sql
docker compose exec database psql -U admin -d test -f /sql/init/02_seed.sql
docker compose exec database psql -U admin -d test -f /sql/init/03_analyze.sql
```

## Подключение

| Что               | Как                                                          |
|-------------------|--------------------------------------------------------------|
| psql в контейнере | `docker compose exec database psql -U admin -d test`         |
| psql с хоста      | `psql -h localhost -p 5432 -U admin -d test` (пароль `root`) |
| pgAdmin           | http://localhost:5050, `admin@admin.com` / `root`            |
| Сеть Docker       | `test-sql-lab`                                               |

Для задач «на две сессии» открой два терминала с `psql` — они помечены в
`TASKS.md` как **[2 сессии]**.

## Что в базе

| Таблица                          | Строк      | Зачем                                                                        |
|----------------------------------|------------|------------------------------------------------------------------------------|
| `customers`                      | 50 000     | клиенты; `city`/`postal_code` скоррелированы (задача на `CREATE STATISTICS`) |
| `customers_staging`              | 24 500     | «грязная» выгрузка с дублями email — дедупликация                            |
| `employees`                      | 200        | иерархия `manager_id` — рекурсивные CTE                                      |
| `categories`                     | 44         | дерево категорий на 3 уровня                                                 |
| `products`                       | 5 000      | `jsonb`-атрибуты, массив `tags` — GIN, pg_trgm                               |
| `orders`                         | 300 000    | заказы за 2 года, **без вторичных индексов**                                 |
| `order_items`                    | 750 000    | позиции заказов                                                              |
| `payments`                       | ~291 000   | частичные оплаты, `failed`, возвраты                                         |
| `events`                         | ~1 042 000 | партиционирована по месяцам + `DEFAULT` с данными 2026 года                  |
| `big_table`                      | 1 000 000  | полигон для миграций и `VACUUM`/bloat                                        |
| `accounts`, `account_operations` | 10 000     | переводы денег: блокировки, deadlock                                         |
| `job_queue`                      | 20 000     | очередь задач: `FOR UPDATE SKIP LOCKED`                                      |
| `product_stock`                  | 15 000     | остатки: UPSERT, гонки                                                       |
| `exchange_rates`                 | 2 196      | курсы по дням: as-of join, `LATERAL`                                         |

Важно: вторичные индексы на `orders`, `order_items` и `events` намеренно **не
созданы** — их добавление и есть часть задач. В `products`, наоборот, оставлены
избыточный и неиспользуемый индексы (задача E10).

## Что включено в конфигурации Postgres

- `pg_stat_statements` — статистика по запросам (задача E18);
- `auto_explain` — выключен (`auto_explain.log_min_duration = -1`), включается
  в сессии: `SET auto_explain.log_min_duration = '100ms';`
- `log_lock_waits = on`, `deadlock_timeout = 1s` — ожидания блокировок и
  deadlock'и видны в `docker compose logs database`;
- `track_io_timing = on` — работают `I/O Timings` в `EXPLAIN (BUFFERS)`;
- `work_mem = 8MB` — намеренно небольшой, чтобы тяжёлые сортировки уходили на
  диск (задача E17);
- расширения: `pg_trgm`, `btree_gin`, `pgstattuple`.

## Полезные команды psql

```
\dt+                -- таблицы с размерами
\d+ orders          -- структура таблицы и индексы
\d+ events          -- партиции
\di+                -- индексы
\timing on          -- показывать время выполнения
\x auto             -- удобный вывод широких строк
\e                  -- редактировать запрос в редакторе
\watch 1            -- повторять последний запрос раз в секунду (мониторинг)
```

Шаблон разбора запроса:

```text
EXPLAIN (ANALYZE, BUFFERS, SETTINGS) <запрос>;
```

## Как тренироваться

1. Идти по `TASKS.md` разделами, начиная с A (JOIN) или сразу с E (EXPLAIN),
   если база SQL уже уверенная.
2. Для задач на производительность записывать до/после: тип узла плана,
   `Execution Time`, `Buffers`.
3. После экспериментов с индексами возвращать стенд в исходное состояние —
   иначе задачи «до индекса» перестанут воспроизводиться:

```text
-- посмотреть, что успел насоздавать
SELECT indexrelname FROM pg_stat_user_indexes WHERE relname = 'orders';
DROP INDEX <имя>;
```

Либо просто `docker compose down -v && docker compose up -d`.

1. Устные вопросы (разделы J и K в `TASKS.md`) проговаривать вслух — на
   собеседовании проверяют не только запросы. Раздел J — про саму базу, раздел
   K — про то, как с ней работает PHP-приложение; второй спрашивают не реже
   первого.
