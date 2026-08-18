-- =============================================================================
-- SQL LAB: генерация тестовых данных
-- =============================================================================
-- Объёмы можно уменьшить, поправив \set ниже (для слабой машины хватит /10).
-- Полная генерация занимает ~1-3 минуты.
-- =============================================================================

\set ON_ERROR_STOP on
\timing on
\echo '=== [2/3] seed ==='

\set n_customers 50000
\set n_products  5000
\set n_orders    300000
\set n_events    1000000
\set n_big       1000000
\set n_jobs      20000

SET client_min_messages = warning;
SET synchronous_commit = off;

-- фиксированный seed: данные воспроизводимы между пересозданиями стенда
SELECT setseed(0.4242);

-- -----------------------------------------------------------------------------
-- categories: 8 корневых + 24 дочерних
-- -----------------------------------------------------------------------------
INSERT INTO categories (id, parent_id, name, slug) VALUES
    (1, NULL, 'Электроника',   'electronics'),
    (2, NULL, 'Одежда',        'clothing'),
    (3, NULL, 'Дом и сад',     'home'),
    (4, NULL, 'Спорт',         'sport'),
    (5, NULL, 'Книги',         'books'),
    (6, NULL, 'Красота',       'beauty'),
    (7, NULL, 'Авто',          'auto'),
    (8, NULL, 'Детям',         'kids');

INSERT INTO categories (id, parent_id, name, slug)
SELECT 8 + g,
       1 + ((g - 1) / 3),
       'Подкатегория ' || g,
       'sub-' || g
FROM generate_series(1, 24) g;

-- третий уровень иерархии (для рекурсивных обходов)
INSERT INTO categories (id, parent_id, name, slug)
SELECT 32 + g,
       9 + ((g - 1) % 6),
       'Подподкатегория ' || g,
       'subsub-' || g
FROM generate_series(1, 12) g;

-- -----------------------------------------------------------------------------
-- products
-- -----------------------------------------------------------------------------
INSERT INTO products (id, category_id, sku, name, price, cost, attributes, tags, is_active, created_at)
SELECT g,
       9 + (g % 36),
       'SKU-' || lpad(g::text, 6, '0'),
       (ARRAY['Кабель','Ноутбук','Футболка','Лампа','Мяч','Книга','Крем','Шина','Кукла','Наушники'])[1 + (g % 10)]
           || ' ' || (ARRAY['Pro','Lite','Max','Basic','Ultra'])[1 + (g % 5)] || ' ' || g,
       round((random() * 49900 + 100)::numeric, 2),
       round((random() * 20000 + 50)::numeric, 2),
       jsonb_build_object(
           'color',  (ARRAY['red','green','blue','black','white'])[1 + (g % 5)],
           'size',   (ARRAY['S','M','L','XL'])[1 + (g % 4)],
           'weight', round((random() * 20)::numeric, 2),
           'brand',  (ARRAY['acme','globex','initech','umbrella','soylent'])[1 + (g % 5)]
       ),
       CASE g % 4
           WHEN 0 THEN ARRAY['new','sale']
           WHEN 1 THEN ARRAY['hit']
           WHEN 2 THEN ARRAY['sale','clearance']
           ELSE ARRAY['new']
       END,
       random() < 0.9,
       timestamptz '2023-01-01' + (random() * 900) * interval '1 day'
FROM generate_series(1, :n_products) g;

-- cost не должен превышать price (для задач на маржинальность)
UPDATE products SET cost = round(price * 0.55, 2) WHERE cost >= price;

SELECT setval(pg_get_serial_sequence('products','id'), (SELECT max(id) FROM products));

-- -----------------------------------------------------------------------------
-- customers
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS city_map;
CREATE TEMP TABLE city_map (idx int, city text, postal_code text, country text);
INSERT INTO city_map VALUES
    ( 1, 'Москва',           '101000', 'RU'),
    ( 2, 'Санкт-Петербург',  '190000', 'RU'),
    ( 3, 'Новосибирск',      '630000', 'RU'),
    ( 4, 'Екатеринбург',     '620000', 'RU'),
    ( 5, 'Казань',           '420000', 'RU'),
    ( 6, 'Нижний Новгород',  '603000', 'RU'),
    ( 7, 'Челябинск',        '454000', 'RU'),
    ( 8, 'Самара',           '443000', 'RU'),
    ( 9, 'Омск',             '644000', 'RU'),
    (10, 'Ростов-на-Дону',   '344000', 'RU'),
    (11, 'Уфа',              '450000', 'RU'),
    (12, 'Красноярск',       '660000', 'RU'),
    (13, 'Воронеж',          '394000', 'RU'),
    (14, 'Пермь',            '614000', 'RU'),
    (15, 'Волгоград',        '400000', 'RU'),
    (16, 'Алматы',           '050000', 'KZ'),
    (17, 'Астана',           '010000', 'KZ'),
    (18, 'Минск',            '220000', 'BY'),
    (19, 'Ереван',           '000010', 'AM'),
    (20, 'Тбилиси',          '000105', 'GE');

INSERT INTO customers (id, email, full_name, city, postal_code, country, segment, registered_at, deleted_at)
SELECT g,
       'user' || g || '@example.com',
       'Клиент ' || g,
       m.city,
       m.postal_code,
       m.country,
       CASE WHEN g % 20 = 0 THEN 'enterprise' WHEN g % 5 = 0 THEN 'smb' ELSE 'retail' END,
       timestamptz '2023-01-01' + (random() * 1000) * interval '1 day',
       CASE WHEN random() < 0.03 THEN timestamptz '2025-06-01' + (random() * 200) * interval '1 day' END
FROM generate_series(1, :n_customers) g
JOIN city_map m ON m.idx = 1 + (g % 20);

SELECT setval(pg_get_serial_sequence('customers','id'), (SELECT max(id) FROM customers));

-- «Грязная» выгрузка: дубли по email в разном регистре и с пробелами
INSERT INTO customers_staging (email, full_name, city, postal_code, country, registered_at)
SELECT CASE WHEN g % 3 = 0 THEN upper('user' || g || '@example.com')
            WHEN g % 7 = 0 THEN '  user' || g || '@example.com  '
            ELSE 'user' || g || '@example.com' END,
       'Клиент ' || g,
       m.city,
       m.postal_code,
       m.country,
       timestamptz '2024-01-01' + (g % 500) * interval '1 day'
FROM generate_series(1, 20000) g
JOIN city_map m ON m.idx = 1 + (g % 20);

-- каждая пятая запись продублирована (иногда трижды)
INSERT INTO customers_staging (email, full_name, city, postal_code, country, registered_at)
SELECT email, full_name, city, postal_code, country, registered_at + interval '1 day'
FROM customers_staging
WHERE (regexp_replace(email, '\D', '', 'g'))::bigint % 5 = 0;

-- часть новых клиентов, которых ещё нет в customers (для INSERT ... ON CONFLICT)
INSERT INTO customers_staging (email, full_name, city, postal_code, country, registered_at)
SELECT 'new_user' || g || '@example.com',
       'Новый клиент ' || g,
       m.city,
       m.postal_code,
       m.country,
       timestamptz '2026-01-01' + (g % 60) * interval '1 day'
FROM generate_series(1, 500) g
JOIN city_map m ON m.idx = 1 + (g % 20);

-- -----------------------------------------------------------------------------
-- employees: 4 уровня иерархии
-- -----------------------------------------------------------------------------
INSERT INTO employees (id, manager_id, full_name, department, position, salary, hired_at)
SELECT g,
       CASE
           WHEN g = 1               THEN NULL          -- CEO
           WHEN g BETWEEN 2 AND 6   THEN 1             -- директора
           WHEN g BETWEEN 7 AND 26  THEN 2 + (g % 5)   -- руководители
           ELSE 7 + (g % 20)                           -- специалисты
       END,
       'Сотрудник ' || g,
       (ARRAY['sales','support','logistics','it','finance'])[1 + (g % 5)],
       CASE
           WHEN g = 1              THEN 'ceo'
           WHEN g BETWEEN 2 AND 6  THEN 'director'
           WHEN g BETWEEN 7 AND 26 THEN 'head'
           ELSE 'specialist'
       END,
       CASE
           WHEN g = 1              THEN 900000
           WHEN g BETWEEN 2 AND 6  THEN 500000 + (random() * 100000)::int
           WHEN g BETWEEN 7 AND 26 THEN 250000 + (random() * 100000)::int
           ELSE 80000 + (random() * 120000)::int
       END,
       date '2019-01-01' + (random() * 2300)::int
FROM generate_series(1, 200) g;

-- -----------------------------------------------------------------------------
-- orders: 2 года истории, перекос по статусам и каналам
-- -----------------------------------------------------------------------------
INSERT INTO orders (customer_id, employee_id, status, channel, created_at, shipped_at, total_amount)
SELECT
    1 + (random() * (:n_customers - 1))::int,
    CASE WHEN random() < 0.7 THEN 27 + (random() * 173)::int END,
    (ARRAY['new','paid','paid','shipped','shipped','delivered','delivered',
           'delivered','cancelled','returned'])[1 + (random() * 9)::int],
    (ARRAY['web','web','web','mobile','mobile','partner','offline'])[1 + (random() * 6)::int],
    ts,
    CASE WHEN random() < 0.7 THEN ts + (random() * 10) * interval '1 day' END,
    0
FROM (
    SELECT timestamptz '2024-01-01' + (random() * 730) * interval '1 day' AS ts
    FROM generate_series(1, :n_orders)
) s;

-- -----------------------------------------------------------------------------
-- order_items: 1-4 позиции на заказ (~750 тыс. строк)
-- -----------------------------------------------------------------------------
INSERT INTO order_items (order_id, product_id, qty, unit_price, discount)
SELECT o.id,
       p.id,
       1 + (random() * 4)::int,
       round(p.price * (1 - random() * 0.05)::numeric, 2),
       (ARRAY[0,0,0,0,5,10,15,20])[1 + (random() * 7)::int]
FROM orders o
CROSS JOIN LATERAL generate_series(1, 1 + (o.id % 4)) AS gs(k)
JOIN products p ON p.id = 1 + ((o.id * 7 + gs.k * 31) % :n_products);

UPDATE orders o
SET total_amount = t.amount
FROM (
    SELECT order_id,
           round(sum(qty * unit_price * (100 - discount) / 100.0), 2) AS amount
    FROM order_items
    GROUP BY order_id
) t
WHERE t.order_id = o.id;

-- -----------------------------------------------------------------------------
-- payments: часть заказов не оплачена, часть оплачена двумя платежами,
-- есть failed-попытки и возвраты
-- -----------------------------------------------------------------------------
INSERT INTO payments (order_id, amount, method, status, paid_at)
SELECT o.id,
       o.total_amount,
       (ARRAY['card','card','card','sbp','sbp','cash','invoice'])[1 + (random() * 6)::int],
       'succeeded',
       o.created_at + (random() * 48) * interval '1 hour'
FROM orders o
WHERE o.status IN ('paid','shipped','delivered','returned')
  AND o.id % 10 <> 3      -- эти заказы оплачиваются двумя платежами (ниже)
  AND o.id % 100 <> 7;    -- а эти «потеряли» оплату: успешных платежей нет вовсе

-- частичные оплаты (двумя транзакциями) для каждого 10-го заказа
INSERT INTO payments (order_id, amount, method, status, paid_at)
SELECT o.id,
       round(o.total_amount / 2, 2),
       'card',
       'succeeded',
       o.created_at + (random() * 24) * interval '1 hour'
FROM orders o
WHERE o.status IN ('paid','shipped','delivered')
  AND o.id % 10 = 3;

INSERT INTO payments (order_id, amount, method, status, paid_at)
SELECT o.id,
       round(o.total_amount / 2, 2),
       'sbp',
       'succeeded',
       o.created_at + (24 + random() * 72) * interval '1 hour'
FROM orders o
WHERE o.status IN ('paid','shipped','delivered')
  AND o.id % 10 = 3
  AND o.id % 20 <> 13;   -- часть заказов так и осталась оплаченной наполовину

-- неудачные попытки оплаты
INSERT INTO payments (order_id, amount, method, status, paid_at)
SELECT o.id, o.total_amount, 'card', 'failed', o.created_at + interval '5 minutes'
FROM orders o
WHERE o.id % 17 = 0;

-- возвраты по returned-заказам
INSERT INTO payments (order_id, amount, method, status, paid_at)
SELECT o.id, -o.total_amount, 'card', 'refunded', o.created_at + interval '15 days'
FROM orders o
WHERE o.status = 'returned';

-- «битые» данные: у части заказов total_amount не совпадает с суммой позиций
-- (задача C7 — найти рассинхрон)
UPDATE orders
SET total_amount = round(total_amount * 1.13, 2)
WHERE id % 1500 = 0;

-- -----------------------------------------------------------------------------
-- accounts / job_queue / product_stock
-- -----------------------------------------------------------------------------
INSERT INTO accounts (customer_id, balance)
SELECT id, round((random() * 100000)::numeric, 2)
FROM customers
WHERE id % 5 = 0;

INSERT INTO job_queue (status, priority, payload, created_at)
SELECT CASE WHEN g % 50 = 0 THEN 'failed' WHEN g % 20 = 0 THEN 'done' ELSE 'pending' END,
       (random() * 10)::int,
       jsonb_build_object('type', (ARRAY['email','sms','push','report'])[1 + (g % 4)],
                          'order_id', 1 + (random() * 299999)::int),
       now() - (random() * 10) * interval '1 day'
FROM generate_series(1, :n_jobs) g;

INSERT INTO product_stock (product_id, warehouse_id, qty)
SELECT p.id, w, (random() * 500)::int
FROM products p
CROSS JOIN generate_series(1, 3) w;

-- -----------------------------------------------------------------------------
-- events: 1 млн строк за 2025 год в партиционированной таблице
-- -----------------------------------------------------------------------------
INSERT INTO events (customer_id, event_type, created_at, payload)
SELECT 1 + (random() * (:n_customers - 1))::int,
       (ARRAY['page_view','page_view','page_view','search','add_to_cart',
              'checkout','login','logout'])[1 + (random() * 7)::int],
       timestamptz '2025-01-01' + (random() * 364.99) * interval '1 day',
       jsonb_build_object('url', '/p/' || (1 + (random() * 4999)::int),
                          'duration_ms', (random() * 5000)::int,
                          'device', (ARRAY['desktop','mobile','tablet'])[1 + (random() * 2)::int])
FROM generate_series(1, :n_events);

-- плотные «пользовательские сессии» для клиентов 1..50: серии событий с
-- интервалом в минуты, между сериями — часы/дни (задача D10, gaps & islands)
INSERT INTO events (customer_id, event_type, created_at, payload)
SELECT c.customer_id,
       (ARRAY['page_view','page_view','search','add_to_cart','checkout'])[1 + (random() * 4)::int],
       s.started_at + (k.k * (1 + random() * 8)) * interval '1 minute',
       jsonb_build_object('url', '/p/' || (1 + (random() * 4999)::int),
                          'duration_ms', (random() * 3000)::int,
                          'device', 'mobile')
FROM generate_series(1, 50) AS c(customer_id)
CROSS JOIN LATERAL (
    SELECT timestamptz '2025-01-01' + (random() * 363) * interval '1 day' AS started_at
    FROM generate_series(1, 30)
) s
CROSS JOIN LATERAL generate_series(1, 4 + ((s.started_at::date - date '2025-01-01') % 10)) AS k(k);

-- события января 2026: партиции на этот месяц нет, поэтому они попадут
-- в events_default (задача H2 — корректно перенести их в новую партицию)
INSERT INTO events (customer_id, event_type, created_at, payload)
SELECT 1 + (random() * (:n_customers - 1))::int,
       (ARRAY['page_view','search','add_to_cart','checkout','login'])[1 + (random() * 4)::int],
       timestamptz '2026-01-01' + (random() * 30.99) * interval '1 day',
       jsonb_build_object('url', '/p/' || (1 + (random() * 4999)::int),
                          'duration_ms', (random() * 5000)::int,
                          'device', (ARRAY['desktop','mobile','tablet'])[1 + (random() * 2)::int])
FROM generate_series(1, 30000);

-- -----------------------------------------------------------------------------
-- big_table: полигон для миграций (ADD COLUMN, CREATE INDEX CONCURRENTLY, ...)
-- -----------------------------------------------------------------------------
INSERT INTO big_table (status, payload, created_at)
SELECT (ARRAY['active','inactive','pending','archived'])[1 + (g % 4)],
       md5(g::text) || md5((g * 7)::text),
       timestamptz '2024-01-01' + (random() * 730) * interval '1 day'
FROM generate_series(1, :n_big) g;

-- -----------------------------------------------------------------------------
-- exchange_rates
-- -----------------------------------------------------------------------------
INSERT INTO exchange_rates (currency, rate_day, rate)
SELECT c.currency,
       d::date,
       round((c.base + random() * c.base * 0.1)::numeric, 6)
FROM generate_series(date '2024-01-01', date '2026-01-01', interval '1 day') d
CROSS JOIN (VALUES ('USD', 90.0), ('EUR', 100.0), ('CNY', 12.5)) AS c(currency, base);

RESET synchronous_commit;

\echo '=== seed done ==='
