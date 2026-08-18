# Ответы к задачам

> Не открывай этот файл, пока не решил задачу сам. Числа в результатах могут
> слегка отличаться (данные генерируются со случайностью), но порядок величин и
> планы должны совпадать.

Все запросы проверены на PostgreSQL 18 на данных из `sql/init/`.

---

## A. JOIN и базовые выборки

### A1

```sql
SELECT c.id,
       c.email,
       c.city,
       count(*)                AS orders_cnt,
       sum(o.total_amount)     AS revenue
FROM customers c
JOIN orders o ON o.customer_id = c.id
WHERE c.deleted_at IS NULL
  AND o.status = 'delivered'
  AND o.created_at >= '2025-01-01'
  AND o.created_at <  '2026-01-01'
GROUP BY c.id, c.email, c.city
ORDER BY revenue DESC
LIMIT 20;
```

Обрати внимание: интервал задан как `>= начало AND < конец`, а не
`BETWEEN '2025-01-01' AND '2025-12-31'` — второй вариант теряет последние сутки
для `timestamptz` и мешает использовать индекс так же эффективно.

### A2

```sql
-- 1) anti-join через LEFT JOIN
SELECT c.id, c.email
FROM customers c
LEFT JOIN orders o ON o.customer_id = c.id
WHERE o.id IS NULL;

-- 2) NOT EXISTS (самый предсказуемый вариант)
SELECT c.id, c.email
FROM customers c
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = c.id);

-- 3) EXCEPT
SELECT id FROM customers
EXCEPT
SELECT customer_id FROM orders;
```

Что говорить на собеседовании:

- варианты 1 и 2 планировщик обычно превращает в один и тот же узел
  `Hash Anti Join` — стоимость одинаковая;
- `EXCEPT` вынужден дедуплицировать оба входа (`HashAggregate`/`Sort`), поэтому
  обычно дороже и возвращает только колонки из списка;
- `NOT IN (SELECT ...)` здесь опасен: при наличии `NULL` в подзапросе результат
  всегда пустой, и планировщик не может использовать anti-join.

### A3

```sql
SELECT o.id,
       o.status,
       o.total_amount,
       COALESCE(p.paid, 0)                        AS paid,
       o.total_amount - COALESCE(p.paid, 0)       AS debt
FROM orders o
LEFT JOIN (
    SELECT order_id, sum(amount) AS paid
    FROM payments
    WHERE status = 'succeeded'
    GROUP BY order_id
) p ON p.order_id = o.id
WHERE o.status IN ('paid','shipped','delivered')
  AND COALESCE(p.paid, 0) < o.total_amount
ORDER BY debt DESC
LIMIT 50;
```

Ключевые моменты: агрегируем платежи **до** join (иначе `LEFT JOIN` размножит
заказы), фильтр `status = 'succeeded'` должен быть внутри подзапроса, а не в
`WHERE` внешнего запроса — иначе `LEFT JOIN` превратится в `INNER`, и заказы без
платежей исчезнут. `COALESCE` обязателен: сравнение `NULL < total_amount` даёт
`NULL`, то есть строка не пройдёт фильтр.

На стенде: ~2 300 заказов вообще без успешных платежей и ~12 000 недоплаченных.

### A4

`NOT IN` с подзапросом, который возвращает `NULL`, всегда даёт пустой результат:
`id NOT IN (1, 2, NULL)` — это `id <> 1 AND id <> 2 AND id <> NULL`, а последнее
никогда не `TRUE`. В `orders.employee_id` есть `NULL` (заказы без менеджера).

```sql
-- вариант 1: убрать NULL
SELECT count(*) FROM employees e
WHERE e.id NOT IN (SELECT employee_id FROM orders WHERE employee_id IS NOT NULL);

-- вариант 2 (предпочтительный): NOT EXISTS, он NULL-безопасен
SELECT count(*) FROM employees e
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.employee_id = e.id);
```

Правило: в проде используем `NOT EXISTS`, а `NOT IN` — только по колонке с
`NOT NULL`.

### A5

```sql
SELECT c.id,
       c.name,
       count(p.id) FILTER (WHERE p.is_active) AS active_products
FROM categories c
JOIN categories parent ON parent.id = c.parent_id AND parent.parent_id IS NULL
LEFT JOIN products p ON p.category_id = c.id
GROUP BY c.id, c.name
ORDER BY active_products DESC, c.id;
```

`count(p.id)` (а не `count(*)`) даёт 0 для категорий без товаров, потому что
`count` по колонке не считает `NULL`. `FILTER` отсекает неактивные товары, не
превращая `LEFT JOIN` в `INNER`.

### A6

```sql
WITH last_orders AS (
    SELECT id, created_at, total_amount
    FROM orders
    ORDER BY created_at DESC
    LIMIT 100
)
SELECT o.id,
       o.created_at::date            AS order_day,
       o.total_amount,
       r.rate_day                    AS rate_taken_from,
       r.rate,
       round(o.total_amount / r.rate, 2) AS amount_usd
FROM last_orders o
LEFT JOIN LATERAL (
    SELECT er.rate_day, er.rate
    FROM exchange_rates er
    WHERE er.currency = 'USD'
      AND er.rate_day <= o.created_at::date
    ORDER BY er.rate_day DESC
    LIMIT 1
) r ON true
ORDER BY o.created_at DESC;
```

Это as-of join: для каждой строки берём последнее значение «не позже» даты.
`LEFT JOIN LATERAL ... ON true` вместо `CROSS JOIN LATERAL` — чтобы заказ не
исчез, если курса нет вообще. Сначала сужаем набор до 100 заказов в CTE, иначе
подзапрос выполнится 300 000 раз.

### A7

`payments` содержит несколько строк на заказ (частичные оплаты, `failed`,
`refunded`), поэтому `LEFT JOIN` размножает заказы: строк будет столько, сколько
пар (заказ, платёж).

Варианты «одна строка на заказ»:

```sql
-- агрегат в подзапросе: один проход по payments, обычно самый дешёвый
SELECT o.id, COALESCE(p.paid, 0)
FROM orders o
LEFT JOIN (SELECT order_id, sum(amount) paid FROM payments
           WHERE status='succeeded' GROUP BY order_id) p ON p.order_id = o.id;

-- LATERAL: хорош, когда заказов мало (LIMIT), плох на всей таблице (N запросов)
SELECT o.id, COALESCE(p.paid, 0)
FROM orders o
LEFT JOIN LATERAL (SELECT sum(amount) paid FROM payments
                   WHERE order_id = o.id AND status='succeeded') p ON true;

-- оконная функция: не сокращает строки, только считает сумму в каждой строке,
-- потом нужен DISTINCT/фильтр — обычно самый дорогой вариант
```

Вывод: агрегация до join (hash aggregate + hash join) масштабируется линейно,
`LATERAL` — это nested loop, выгодный только при малом числе внешних строк.

### A8

```sql
SELECT a.id AS customer_a,
       b.id AS customer_b,
       a.city,
       a.registered_at::date AS registered_day
FROM customers a
JOIN customers b
  ON b.city = a.city
 AND b.registered_at::date = a.registered_at::date
 AND b.id > a.id          -- пара один раз и без самопар
ORDER BY a.city, registered_day, a.id
LIMIT 50;
```

`b.id > a.id` решает сразу две проблемы: убирает пары «сам с собой» и
дубли (A,B)/(B,A). Условие `b.id <> a.id` дало бы каждую пару дважды.

### A9

```sql
-- DISTINCT ON: один проход + сортировка, обычно быстрее на всей таблице
SELECT DISTINCT ON (oi.order_id)
       oi.order_id, oi.product_id, oi.unit_price, oi.qty
FROM order_items oi
ORDER BY oi.order_id, oi.unit_price DESC;

-- LATERAL: nested loop по заказам, выигрывает при LIMIT/малом наборе заказов
SELECT o.id, i.product_id, i.unit_price
FROM orders o
CROSS JOIN LATERAL (
    SELECT product_id, unit_price
    FROM order_items oi
    WHERE oi.order_id = o.id
    ORDER BY unit_price DESC
    LIMIT 1
) i;
```

`DISTINCT ON` — расширение PostgreSQL: колонки в `DISTINCT ON` должны стоять
первыми в `ORDER BY`. На 750k позиций он выигрывает, потому что делает один
проход + сортировку вместо 300 000 обращений к таблице.

---

## B. Группировка и агрегатные функции

### B1

```sql
WITH months AS (
    SELECT generate_series('2025-01-01'::date, '2025-12-01'::date, interval '1 month') AS month_start
)
SELECT to_char(m.month_start, 'YYYY-MM')                 AS month,
       count(p.id)                                       AS payments_cnt,
       COALESCE(sum(p.amount), 0)                        AS revenue,
       COALESCE(round(avg(p.amount), 2), 0)              AS avg_payment
FROM months m
LEFT JOIN payments p
       ON p.status = 'succeeded'
      AND p.paid_at >= m.month_start
      AND p.paid_at <  m.month_start + interval '1 month'
GROUP BY m.month_start
ORDER BY m.month_start;
```

Календарь из `generate_series` + `LEFT JOIN` — стандартный приём, чтобы «пустые»
периоды не выпадали из отчёта. Условия по платежам обязаны быть в `ON`, а не в
`WHERE`.

### B2

```sql
SELECT channel,
       count(*)                                      AS total,
       count(*) FILTER (WHERE status = 'cancelled')  AS cancelled,
       round(100.0 * count(*) FILTER (WHERE status = 'cancelled') / count(*), 2) AS cancel_pct
FROM orders
GROUP BY channel
ORDER BY cancel_pct DESC;
```

`FILTER` читается лучше, чем `sum(CASE WHEN ... THEN 1 ELSE 0 END)`, и работает
для любых агрегатов. `100.0` (а не `100`) — иначе целочисленное деление.

### B3

```sql
SELECT c.id,
       c.email,
       count(*)            AS orders_cnt,
       sum(o.total_amount) AS revenue
FROM customers c
JOIN orders o ON o.customer_id = c.id
WHERE o.created_at >= '2025-01-01' AND o.created_at < '2026-01-01'
GROUP BY c.id, c.email
HAVING count(*) > 5 AND sum(o.total_amount) > 300000
ORDER BY revenue DESC;
```

`WHERE` отсекает строки до группировки (поэтому в группы попадут только заказы
2025 года), `HAVING` фильтрует уже посчитанные группы. Если условие по году
перенести в `HAVING`, придётся агрегировать все заказы всех лет — дороже, а
логика по количеству/сумме сломается.

### B4

```sql
SELECT y,
       m,
       sum(amount)   AS revenue,
       grouping(y, m) AS grp,
       CASE grouping(y, m)
           WHEN 0 THEN 'месяц'
           WHEN 1 THEN 'итог за год'
           WHEN 3 THEN 'итог за всё время'
       END AS level
FROM (
    SELECT extract(year  FROM paid_at)::int AS y,
           extract(month FROM paid_at)::int AS m,
           amount
    FROM payments
    WHERE status = 'succeeded'
) s
GROUP BY ROLLUP (y, m)
ORDER BY y NULLS LAST, m NULLS LAST;
```

`grouping(y, m)` возвращает битовую маску: 0 — обе колонки в группировке,
1 — свёрнут месяц, 3 — свёрнуты и год, и месяц. Это единственный надёжный способ
отличить «итоговую» строку от строки, где значение действительно `NULL`.

### B5

```sql
SELECT percentile_cont(0.5)  WITHIN GROUP (ORDER BY total_amount) AS median_cont,
       percentile_disc(0.5)  WITHIN GROUP (ORDER BY total_amount) AS median_disc,
       percentile_cont(0.9)  WITHIN GROUP (ORDER BY total_amount) AS p90,
       percentile_cont(0.99) WITHIN GROUP (ORDER BY total_amount) AS p99,
       avg(total_amount)                                          AS avg_amount
FROM orders;
```

`percentile_disc` возвращает **существующее** значение из набора,
`percentile_cont` интерполирует между двумя соседними, поэтому может выдать
сумму, которой ни у одного заказа нет. Для денег обычно берут `disc`, для
метрик задержек — `cont`. Заодно видно, что `avg` заметно выше медианы —
распределение с тяжёлым правым хвостом.

### B6

```sql
SELECT count(*)                                          AS rows_total,
       count(order_id)                                   AS non_null_order_id,
       count(DISTINCT order_id)                          AS distinct_orders,
       sum(amount)                                       AS sum_all,
       sum(amount) FILTER (WHERE status = 'succeeded')    AS sum_succeeded
FROM payments;
```

- `count(*)` — все строки, включая `failed` и `refunded`;
- `count(order_id)` здесь равен `count(*)`, потому что колонка `NOT NULL`; на
  nullable-колонке был бы меньше;
- `count(DISTINCT order_id)` меньше — у части заказов по 2-3 платежа;
- `sum(amount)` искажён: `refunded` записаны отрицательными суммами;
- корректная «выручка» — только с `FILTER (WHERE status = 'succeeded')`.

`count(DISTINCT ...)` дороже: требует сортировки/хеширования уникальных
значений, тогда как `count(*)` — простой счётчик.

### B7

```sql
WITH top_orders AS (
    SELECT id, total_amount
    FROM orders
    ORDER BY total_amount DESC
    LIMIT 10
)
SELECT t.id,
       t.total_amount,
       string_agg(p.name || ' x' || oi.qty, ', ' ORDER BY oi.unit_price DESC) AS items,
       count(*) AS positions
FROM top_orders t
JOIN order_items oi ON oi.order_id = t.id
JOIN products p     ON p.id = oi.product_id
GROUP BY t.id, t.total_amount
ORDER BY t.total_amount DESC;
```

`ORDER BY` внутри агрегата — важная деталь: без него порядок элементов в строке
не определён. `array_agg` вместо `string_agg` даст массив, что удобнее для
приложения.

### B8

```sql
-- вариант 1: скалярный подзапрос
SELECT department,
       count(*)                        AS headcount,
       round(avg(salary), 2)           AS avg_salary,
       round(avg(salary) - (SELECT avg(salary) FROM employees), 2) AS diff_abs,
       round(100.0 * (avg(salary) - (SELECT avg(salary) FROM employees))
                   / (SELECT avg(salary) FROM employees), 2)       AS diff_pct
FROM employees
GROUP BY department
ORDER BY avg_salary DESC;

-- вариант 2: оконная функция поверх агрегата
SELECT department,
       headcount,
       avg_salary,
       round(avg_salary - avg(avg_salary) OVER (), 2) AS diff_vs_avg_of_avg
FROM (
    SELECT department, count(*) AS headcount, round(avg(salary), 2) AS avg_salary
    FROM employees
    GROUP BY department
) s
ORDER BY avg_salary DESC;
```

Важная тонкость: во втором варианте `avg(avg_salary) OVER ()` — это «среднее из
средних по департаментам», а не средняя зарплата по компании. Если нужна именно
средняя по компании, применяй оконную функцию к исходным строкам:
`avg(salary) OVER ()` до группировки, либо вариант 1.

### B9

```sql
SELECT c.id AS category_id, c.name, t.product_id, t.product_name, t.revenue
FROM categories c
CROSS JOIN LATERAL (
    SELECT p.id AS product_id,
           p.name AS product_name,
           sum(oi.qty * oi.unit_price * (100 - oi.discount) / 100.0) AS revenue
    FROM products p
    JOIN order_items oi ON oi.product_id = p.id
    WHERE p.category_id = c.id
    GROUP BY p.id, p.name
    ORDER BY revenue DESC
    LIMIT 3
) t
ORDER BY c.id, t.revenue DESC;
```

Без индекса на `order_items(product_id)` это будет медленно: для каждой из 36
категорий сканируется `order_items`. Оконная версия (D3) делает один проход и
обычно быстрее; `LATERAL` выигрывает, когда категорий мало и есть индекс.

### B10

```sql
SELECT p.id, p.name, p.price
FROM products p
WHERE p.is_active
  AND EXISTS (SELECT 1 FROM product_stock s WHERE s.product_id = p.id AND s.qty > 0)
  AND NOT EXISTS (SELECT 1 FROM order_items oi WHERE oi.product_id = p.id)
ORDER BY p.price DESC;
```

`NOT EXISTS` лучше `NOT IN`, потому что: NULL-безопасен, превращается в
`Anti Join`, и умеет останавливаться на первой найденной строке. На данных
стенда результат может оказаться пустым — все товары хотя бы раз покупались;
это тоже корректный ответ. Чтобы проверить запрос, добавь товар:

```sql
INSERT INTO products (category_id, sku, name, price, cost)
VALUES (10, 'SKU-NEW-001', 'Никогда не продавался', 1000, 500);
INSERT INTO product_stock VALUES ((SELECT id FROM products WHERE sku='SKU-NEW-001'), 1, 10);
```

---

## C. Подзапросы, CTE, рекурсия

### C1

```sql
-- 1) коррелированный подзапрос: два подзапроса = два обращения на клиента
SELECT c.id,
       (SELECT max(o.created_at) FROM orders o WHERE o.customer_id = c.id) AS last_order_at
FROM customers c
WHERE c.id <= 1000;

-- 2) LATERAL: одно обращение, можно взять несколько колонок сразу
SELECT c.id, o.id AS last_order_id, o.created_at, o.total_amount
FROM customers c
LEFT JOIN LATERAL (
    SELECT id, created_at, total_amount
    FROM orders o
    WHERE o.customer_id = c.id
    ORDER BY o.created_at DESC
    LIMIT 1
) o ON true
WHERE c.id <= 1000;

-- 3) оконная функция: один проход по orders, выгодно на всей таблице
SELECT id AS customer_id, order_id, created_at, total_amount
FROM (
    SELECT c.id, o.id AS order_id, o.created_at, o.total_amount,
           row_number() OVER (PARTITION BY c.id ORDER BY o.created_at DESC) AS rn
    FROM customers c
    JOIN orders o ON o.customer_id = c.id
    WHERE c.id <= 1000
) s
WHERE rn = 1;
```

Смысл: коррелированный подзапрос — это `N` обращений; `LATERAL` — тоже nested
loop, но даёт все нужные колонки за один вызов; оконная функция читает данные
один раз, но сортирует всё. При `WHERE c.id <= 1000` и индексе на
`orders(customer_id, created_at)` выигрывает `LATERAL`; без индекса и на всей
таблице — оконная функция.

### C2

```sql
WITH RECURSIVE tree AS (
    SELECT id, parent_id, name, name AS path, 1 AS level
    FROM categories
    WHERE parent_id IS NULL

    UNION ALL

    SELECT c.id, c.parent_id, c.name, t.path || ' > ' || c.name, t.level + 1
    FROM categories c
    JOIN tree t ON c.parent_id = t.id
)
SELECT id, level, path
FROM tree
ORDER BY path;
```

В рекурсивном CTE обязателен `UNION ALL` (с `UNION` теряются дубли и падает
производительность), якорная часть — корни, рекурсивная — join с самим CTE.
Для защиты от циклов в реальных данных добавляют `level < 10` или массив
пройденных id (`NOT (c.id = ANY(t.path_ids))`).

### C3

```sql
-- все подчинённые сотрудника 2 (вниз по дереву)
WITH RECURSIVE subs AS (
    SELECT id, manager_id, full_name, position, 0 AS depth
    FROM employees WHERE id = 2

    UNION ALL

    SELECT e.id, e.manager_id, e.full_name, e.position, s.depth + 1
    FROM employees e
    JOIN subs s ON e.manager_id = s.id
)
SELECT depth, count(*) AS people, min(full_name) AS example
FROM subs WHERE depth > 0
GROUP BY depth ORDER BY depth;

-- путь от сотрудника 150 до CEO (вверх по дереву)
WITH RECURSIVE chain AS (
    SELECT id, manager_id, full_name, position, 0 AS step
    FROM employees WHERE id = 150

    UNION ALL

    SELECT e.id, e.manager_id, e.full_name, e.position, c.step + 1
    FROM employees e
    JOIN chain c ON c.manager_id = e.id
)
SELECT step, id, full_name, position FROM chain ORDER BY step;
```

Разница только в направлении join: вниз — `e.manager_id = s.id`, вверх —
`c.manager_id = e.id`.

### C4

```sql
EXPLAIN (ANALYZE, BUFFERS)
WITH big AS MATERIALIZED (
    SELECT * FROM orders WHERE status = 'delivered'
)
SELECT (SELECT count(*) FROM big WHERE channel = 'web'),
       (SELECT count(*) FROM big WHERE channel = 'mobile');

EXPLAIN (ANALYZE, BUFFERS)
WITH big AS NOT MATERIALIZED (
    SELECT * FROM orders WHERE status = 'delivered'
)
SELECT (SELECT count(*) FROM big WHERE channel = 'web'),
       (SELECT count(*) FROM big WHERE channel = 'mobile');
```

- `MATERIALIZED` — CTE выполняется один раз, результат складывается в
  `CTE Scan` (в плане виден узел `CTE big`), потом читается дважды.
- `NOT MATERIALIZED` — CTE подставляется в запрос как подзапрос, фильтры
  «проваливаются» внутрь (predicate pushdown), таблица читается дважды, но с
  более узкими условиями.

До PostgreSQL 12 CTE **всегда** был барьером оптимизации (optimization fence).
С 12-й версии однократно используемые CTE без побочных эффектов инлайнятся
автоматически, а ключевые слова `MATERIALIZED` / `NOT MATERIALIZED` дают ручное
управление. Классический ответ на собеседовании: «`WITH` больше не гарантирует
материализацию, и это надо учитывать при переносе запросов из старых версий».

### C5

```sql
WITH normalized AS (
    SELECT lower(btrim(email))                    AS email,
           btrim(full_name)                       AS full_name,
           city,
           postal_code,
           country,
           registered_at,
           row_number() OVER (PARTITION BY lower(btrim(email))
                              ORDER BY registered_at DESC, loaded_at DESC) AS rn
    FROM customers_staging
    WHERE email IS NOT NULL AND btrim(email) <> ''
)
INSERT INTO customers (email, full_name, city, postal_code, country, segment, registered_at)
SELECT email, full_name, city, postal_code, country, 'retail', registered_at
FROM normalized
WHERE rn = 1
ON CONFLICT (email) DO NOTHING
RETURNING id, email;
```

Что тут важно:

- нормализация email (`lower` + `btrim`) — иначе `USER15@...` и `user15@...`
  будут считаться разными;
- `ROW_NUMBER` с `PARTITION BY` по нормализованному ключу и `ORDER BY` по
  свежести — стандартный способ выбрать «главную» запись из дублей;
- `ON CONFLICT (email) DO NOTHING` не даёт упасть на существующих клиентах;
  если нужно обновлять — `DO UPDATE SET ... WHERE customers.registered_at <
  EXCLUDED.registered_at`;
- проверка: в `customers_staging` 24 500 строк и 20 500 уникальных email, из них
  500 новых (`new_user...`) — именно они и вставятся.

### C6

```sql
-- IN
SELECT count(*) FROM customers c
WHERE c.id IN (
    SELECT o.customer_id FROM orders o
    JOIN order_items oi ON oi.order_id = o.id
    JOIN products p ON p.id = oi.product_id
    WHERE p.category_id = 10
);

-- EXISTS
SELECT count(*) FROM customers c
WHERE EXISTS (
    SELECT 1 FROM orders o
    JOIN order_items oi ON oi.order_id = o.id
    JOIN products p ON p.id = oi.product_id
    WHERE o.customer_id = c.id AND p.category_id = 10
);

-- JOIN + DISTINCT
SELECT count(*) FROM (
    SELECT DISTINCT o.customer_id
    FROM orders o
    JOIN order_items oi ON oi.order_id = o.id
    JOIN products p ON p.id = oi.product_id
    WHERE p.category_id = 10
) s;
```

`IN` и `EXISTS` планировщик превращает в `Semi Join` — результат и план обычно
идентичны. `JOIN + DISTINCT` сначала материализует все совпадения (клиент
попадёт в набор столько раз, сколько купил товаров категории), а потом
дедуплицирует — лишняя работа и риск ошибок, если забыть `DISTINCT`.
`EXISTS` предпочтителен: он останавливается на первом совпадении и
NULL-безопасен.

### C7

```sql
WITH calc AS (
    SELECT order_id,
           round(sum(qty * unit_price * (100 - discount) / 100.0), 2) AS items_amount
    FROM order_items
    GROUP BY order_id
)
SELECT o.id,
       o.total_amount,
       c.items_amount,
       o.total_amount - c.items_amount AS diff
FROM orders o
JOIN calc c ON c.order_id = o.id
WHERE abs(o.total_amount - c.items_amount) > 0.01
ORDER BY abs(o.total_amount - c.items_amount) DESC
LIMIT 20;
```

На стенде таких заказов 200 (данные «испорчены» специально). Замени `LIMIT 20`
на `count(*)`, чтобы получить общее количество. В реальном проекте такой запрос
— типовая сверка, которую вешают в мониторинг.

### C8

```sql
WITH RECURSIVE days AS (
    SELECT date '2025-01-01' AS d
    UNION ALL
    SELECT d + 1 FROM days WHERE d < date '2025-12-31'
)
SELECT d.d,
       count(e.id) AS events_cnt
FROM days d
LEFT JOIN events e
       ON e.created_at >= d.d
      AND e.created_at <  d.d + 1
GROUP BY d.d
ORDER BY d.d;
```

Условие `d < '2025-12-31'` в рекурсивной части — это и есть терминатор; без него
CTE зацикливается. В обычной жизни, конечно, `generate_series` —
задача только чтобы уметь писать рекурсию.

---

## D. Оконные функции

### D1

```sql
SELECT customer_id, order_id, created_at, total_amount
FROM (
    SELECT o.customer_id,
           o.id AS order_id,
           o.created_at,
           o.total_amount,
           row_number() OVER (PARTITION BY o.customer_id ORDER BY o.created_at DESC, o.id DESC) AS rn
    FROM orders o
) s
WHERE rn = 1;
```

Оконную функцию нельзя использовать в `WHERE` того же уровня — она вычисляется
после `WHERE`/`GROUP BY`, поэтому нужен подзапрос или CTE. Добавочный
`o.id DESC` в `ORDER BY` делает результат детерминированным при одинаковых
`created_at`. Альтернатива без окна: `DISTINCT ON (customer_id)`.

### D2

```sql
SELECT department,
       full_name,
       salary,
       row_number()  OVER w AS rn,
       rank()        OVER w AS rnk,
       dense_rank()  OVER w AS dense_rnk
FROM employees
WINDOW w AS (PARTITION BY department ORDER BY salary DESC)
ORDER BY department, salary DESC;
```

- `row_number` — всегда уникальный номер, при равных значениях порядок
  произвольный;
- `rank` — одинаковым значениям одинаковый ранг, дальше пропуск (1,1,3);
- `dense_rank` — без пропусков (1,1,2).

Конструкция `WINDOW w AS (...)` избавляет от копипаста одинакового `OVER`.
Практическое правило: «топ-N на группу» — `row_number`; «все, кто набрал
максимум» — `rank`/`dense_rank`.

### D3

```sql
SELECT category_id, product_id, product_name, revenue, rn
FROM (
    SELECT p.category_id,
           p.id   AS product_id,
           p.name AS product_name,
           sum(oi.qty * oi.unit_price * (100 - oi.discount) / 100.0) AS revenue,
           row_number() OVER (PARTITION BY p.category_id
                              ORDER BY sum(oi.qty * oi.unit_price * (100 - oi.discount) / 100.0) DESC) AS rn
    FROM products p
    JOIN order_items oi ON oi.product_id = p.id
    GROUP BY p.category_id, p.id, p.name
) s
WHERE rn <= 3
ORDER BY category_id, rn;
```

Оконная функция может стоять поверх агрегата в том же `SELECT` — окна
вычисляются после `GROUP BY`, поэтому `sum(...)` внутри `OVER (... ORDER BY
sum(...))` — легально.

### D4

```sql
WITH monthly AS (
    SELECT date_trunc('month', paid_at) AS month,
           sum(amount)                  AS revenue
    FROM payments
    WHERE status = 'succeeded'
      AND paid_at >= '2025-01-01' AND paid_at < '2026-01-01'
    GROUP BY 1
)
SELECT to_char(month, 'YYYY-MM') AS month,
       revenue,
       lag(revenue) OVER (ORDER BY month) AS prev_revenue,
       revenue - lag(revenue) OVER (ORDER BY month) AS diff_abs,
       round(100.0 * (revenue - lag(revenue) OVER (ORDER BY month))
                   / nullif(lag(revenue) OVER (ORDER BY month), 0), 2) AS diff_pct,
       CASE
           WHEN lag(revenue) OVER (ORDER BY month) IS NULL THEN 'нет данных'
           WHEN revenue > lag(revenue) OVER (ORDER BY month) THEN 'рост'
           WHEN revenue < lag(revenue) OVER (ORDER BY month) THEN 'падение'
           ELSE 'без изменений'
       END AS trend
FROM monthly
ORDER BY month;
```

`nullif(..., 0)` защищает от деления на ноль. Для первого месяца `lag` вернёт
`NULL` — можно задать значение по умолчанию третьим аргументом:
`lag(revenue, 1, 0) OVER (...)`.

### D5

```sql
WITH daily AS (
    SELECT date_trunc('day', paid_at)::date AS day,
           sum(amount) AS revenue
    FROM payments
    WHERE status = 'succeeded' AND paid_at >= '2025-01-01' AND paid_at < '2026-01-01'
    GROUP BY 1
)
SELECT day,
       revenue,
       sum(revenue) OVER (PARTITION BY date_trunc('month', day)
                          ORDER BY day
                          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_total
FROM daily
ORDER BY day;
```

Про рамки: по умолчанию у оконной функции с `ORDER BY` рамка —
`RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`, то есть в неё попадают
**все строки с тем же значением сортировки** (peers). Если бы мы считали
running total по сырым платежам (несколько платежей в один день), `RANGE` дал бы
одинаковую сумму всем платежам одного дня, а `ROWS` — построчное накопление.
Здесь мы предварительно агрегировали по дням, поэтому разницы нет, но на
собеседовании этот вопрос любят.

### D6

```sql
WITH daily AS (
    SELECT created_at::date AS day, count(*) AS cnt
    FROM events
    WHERE created_at >= '2025-01-01' AND created_at < '2026-01-01'
    GROUP BY 1
)
SELECT day,
       cnt,
       round(avg(cnt) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 1) AS ma7,
       count(*) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW) AS days_in_window
FROM daily
ORDER BY day;
```

`days_in_window` показывает, что первые 6 строк считаются по неполному окну —
в отчётах такие значения обычно скрывают. Если в данных бывают пропущенные дни,
`ROWS` считает «7 строк», а не «7 дней»; чтобы считать календарно, нужен
`RANGE BETWEEN interval '6 days' PRECEDING AND CURRENT ROW` по дате.

### D7

```sql
WITH per_customer AS (
    SELECT c.id, COALESCE(sum(o.total_amount), 0) AS revenue
    FROM customers c
    LEFT JOIN orders o ON o.customer_id = c.id AND o.status <> 'cancelled'
    GROUP BY c.id
), q AS (
    SELECT id, revenue, ntile(4) OVER (ORDER BY revenue) AS quartile
    FROM per_customer
)
SELECT quartile,
       count(*)          AS customers,
       min(revenue)      AS min_revenue,
       round(avg(revenue), 2) AS avg_revenue,
       max(revenue)      AS max_revenue
FROM q
GROUP BY quartile
ORDER BY quartile;
```

`ntile(4)` раскидывает строки на 4 максимально равные группы; при одинаковых
значениях на границе строки могут попасть в разные квартили — если это важно,
используют `percent_rank`/`cume_dist` или `width_bucket`.

### D8

```sql
WITH product_revenue AS (
    SELECT p.category_id,
           p.id,
           p.name,
           sum(oi.qty * oi.unit_price * (100 - oi.discount) / 100.0) AS revenue
    FROM products p
    JOIN order_items oi ON oi.product_id = p.id
    GROUP BY p.category_id, p.id, p.name
)
SELECT category_id,
       id,
       name,
       round(revenue, 2) AS revenue,
       round(sum(revenue) OVER (PARTITION BY category_id), 2) AS category_revenue,
       round(100.0 * revenue / sum(revenue) OVER (PARTITION BY category_id), 2) AS share_pct
FROM product_revenue
ORDER BY category_id, share_pct DESC;
```

Оконный `sum() OVER (PARTITION BY ...)` без `ORDER BY` — это агрегат по всей
партиции, но с сохранением строк. Именно этим оконные функции отличаются от
`GROUP BY`: строки не сворачиваются.

### D9

```sql
SELECT DISTINCT
       o.customer_id,
       first_value(o.id)           OVER w AS first_order_id,
       first_value(o.total_amount) OVER w AS first_amount,
       last_value(o.id)            OVER w_full AS last_order_id,
       last_value(o.total_amount)  OVER w_full AS last_amount
FROM orders o
WHERE o.customer_id <= 100
WINDOW w      AS (PARTITION BY o.customer_id ORDER BY o.created_at),
       w_full AS (PARTITION BY o.customer_id ORDER BY o.created_at
                  ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
ORDER BY o.customer_id;
```

Подвох: рамка по умолчанию — `RANGE UNBOUNDED PRECEDING AND CURRENT ROW`,
поэтому «наивный» `last_value(...) OVER (PARTITION BY ... ORDER BY ...)`
вернёт текущую строку, а не последнюю в партиции. Лечится явной рамкой
`ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING` (как в `w_full`)
или заменой на `first_value` с обратной сортировкой. Альтернатива без
`DISTINCT` — агрегаты `min/max` по `row_number` или два `DISTINCT ON`.

### D10

```sql
WITH e AS (
    SELECT customer_id,
           created_at,
           lag(created_at) OVER (PARTITION BY customer_id ORDER BY created_at) AS prev_at
    FROM events
    WHERE customer_id <= 50
), marked AS (
    SELECT *,
           CASE WHEN prev_at IS NULL
                  OR created_at - prev_at > interval '30 minutes'
                THEN 1 ELSE 0 END AS is_new_session
    FROM e
), sessions AS (
    SELECT *,
           sum(is_new_session) OVER (PARTITION BY customer_id ORDER BY created_at) AS session_no
    FROM marked
)
SELECT customer_id,
       session_no,
       min(created_at)                  AS started_at,
       max(created_at)                  AS finished_at,
       max(created_at) - min(created_at) AS duration,
       count(*)                         AS events_cnt
FROM sessions
GROUP BY customer_id, session_no
HAVING count(*) >= 3
ORDER BY events_cnt DESC, customer_id, session_no
LIMIT 50;
```

Классический gaps & islands в три шага: `lag` → флаг разрыва → накопительная
сумма флагов как идентификатор группы. Тот же приём применяется для «дней
подряд», «непрерывных периодов подписки», «серий побед».

### D11

```sql
WITH o AS (
    SELECT customer_id,
           id,
           created_at,
           total_amount,
           lag(total_amount, 1) OVER w AS prev1,
           lag(total_amount, 2) OVER w AS prev2
    FROM orders
    WINDOW w AS (PARTITION BY customer_id ORDER BY created_at, id)
)
SELECT customer_id, id AS third_order_id, prev2, prev1, total_amount
FROM o
WHERE prev2 IS NOT NULL
  AND prev1 > prev2
  AND total_amount > prev1
ORDER BY customer_id
LIMIT 50;
```

`lag(col, 2)` смотрит на две строки назад в пределах партиции. Проверка
`prev2 IS NOT NULL` отсекает начало истории клиента.

### D12

```sql
WITH daily AS (
    SELECT paid_at::date AS day, sum(amount) AS revenue
    FROM payments
    WHERE status = 'succeeded'
    GROUP BY 1
), with_month AS (
    SELECT day,
           revenue,
           date_trunc('month', day) AS month,
           max(revenue) OVER (PARTITION BY date_trunc('month', day)) AS month_max,
           avg(revenue) OVER (PARTITION BY date_trunc('month', day)) AS month_avg
    FROM daily
)
SELECT to_char(month, 'YYYY-MM') AS month,
       day,
       round(revenue, 2)   AS revenue,
       round(month_avg, 2) AS month_avg,
       round(100.0 * (revenue - month_avg) / month_avg, 1) AS pct_above_avg
FROM with_month
WHERE revenue = month_max
ORDER BY month;
```

### D13

```sql
-- сначала посмотреть, что удаляем
WITH ranked AS (
    SELECT ctid,
           row_number() OVER (PARTITION BY lower(btrim(email))
                              ORDER BY registered_at DESC, loaded_at DESC) AS rn
    FROM customers_staging
)
SELECT count(*) FROM ranked WHERE rn > 1;

-- удаление дублей (таблица без PK — идентифицируем строки по ctid)
BEGIN;
WITH ranked AS (
    SELECT ctid,
           row_number() OVER (PARTITION BY lower(btrim(email))
                              ORDER BY registered_at DESC, loaded_at DESC) AS rn
    FROM customers_staging
)
DELETE FROM customers_staging s
USING ranked r
WHERE s.ctid = r.ctid AND r.rn > 1;
-- проверяем количество и только потом COMMIT
COMMIT;
```

`ctid` — физический адрес версии строки (блок, смещение). Использовать его
можно только внутри одной транзакции и при отсутствии конкурентных
`UPDATE`/`VACUUM FULL`: после обновления строки её `ctid` меняется. Это рабочий
инструмент именно для разовой чистки таблиц без первичного ключа.

---

## E. Индексы, EXPLAIN и оптимизация

### E1

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, created_at, status, total_amount
FROM orders
WHERE customer_id = 12345
  AND created_at >= '2025-04-01' AND created_at < '2025-07-01'
ORDER BY created_at;
```

До создания индекса (реальный замер на стенде):

```
Sort (actual time=12.657..15.492 rows=1.00 loops=1)
  Sort Key: created_at
  Buffers: shared hit=6359
  ->  Gather (Workers Launched: 2)
        ->  Parallel Seq Scan on orders (rows=0.33 loops=3)
              Rows Removed by Filter: 100000
Execution Time: 15.635 ms
```

Прочитано 6 359 буферов (≈50 МБ), отброшено 300 000 строк — ради одной.

```sql
CREATE INDEX orders_customer_created_idx ON orders (customer_id, created_at);
ANALYZE orders;
```

После:

```
Index Scan using orders_customer_created_idx on orders (actual time=0.045..0.048 rows=1.00)
  Index Cond: ((customer_id = 12345) AND (created_at >= ...) AND (created_at < ...))
  Buffers: shared hit=1 read=3
Execution Time: 0.085 ms
```

Итого: 15.6 мс → 0.085 мс (≈180x), 6 359 буферов → 4 (≈1600x). Узел `Sort` из
плана исчез — индекс уже отдаёт строки в нужном порядке, потому что
`created_at` стоит второй колонкой.

### E2

```sql
CREATE INDEX orders_cust_created_idx ON orders (customer_id, created_at);
CREATE INDEX orders_created_cust_idx ON orders (created_at, customer_id);

EXPLAIN (ANALYZE, BUFFERS) SELECT ... /* запрос из E1 */;
SET enable_indexscan = off; -- либо сравнить, принудительно отключая один индекс
```

Планировщик выберет `(customer_id, created_at)`. Причина: в составном B-tree
индексе эффективный поиск идёт по префиксу колонок; равенство должно стоять
первым, диапазон — последним. С `(customer_id, created_at)` индекс сразу
позиционируется на нужного клиента и читает узкий диапазон дат — и результат
уже отсортирован.

С `(created_at, customer_id)` придётся прочитать все заказы за квартал
(~37 000 строк) и отфильтровать по клиенту.

Правило (устно): **сначала колонки с равенством, потом с диапазоном, потом те,
что нужны только для сортировки**; колонки, по которым фильтра нет, в начало
ставить бессмысленно. Полезный вывод: индекс `(a, b)` покрывает запросы по `a`
и по `a, b`, но не по `b` отдельно.

### E3

```sql
CREATE INDEX orders_status_idx      ON orders (status);
CREATE INDEX orders_new_partial_idx ON orders (created_at) WHERE status = 'new';

SELECT indexrelname, pg_size_pretty(pg_relation_size(indexrelid))
FROM pg_stat_user_indexes WHERE relname = 'orders';

EXPLAIN (ANALYZE, BUFFERS)
SELECT id, created_at FROM orders
WHERE status = 'new' AND created_at >= '2025-12-01'
ORDER BY created_at;
```

Частичный индекс в разы меньше и целиком попадает в кеш: на стенде
`orders_status_idx` — 2072 кБ, `orders_new_partial_idx` — 392 кБ (в него входит
~10% строк). Планировщик использует его только если условие запроса логически
**следует** из предиката индекса: запрос без `status = 'new'` или с
`status IN ('new','paid')` его не задействует. Если условие приходит параметром
(`status = $1`), planner тоже не сможет доказать применимость при generic plan.

Типовое применение: `WHERE deleted_at IS NULL`, `WHERE status = 'pending'` —
индекс по «горячему» подмножеству.

### E4

```sql
CREATE INDEX orders_cust_created_incl_idx
    ON orders (customer_id, created_at) INCLUDE (total_amount);

EXPLAIN (ANALYZE, BUFFERS)
SELECT customer_id, created_at FROM orders WHERE customer_id = 777;
```

В плане: `Index Only Scan using ... (actual ...) Heap Fetches: 0`.
`Index Only Scan` возможен, когда все запрошенные колонки есть в индексе **и**
страница таблицы отмечена как «all visible» в visibility map.

`Heap Fetches` — сколько раз всё-таки пришлось идти в heap за проверкой
видимости. Сразу после `UPDATE`/`INSERT` visibility map устаревает, и
`Heap Fetches > 0`; после `VACUUM ANALYZE orders` снова становится 0. `INCLUDE`
добавляет колонку в листовые страницы индекса, не участвуя в сортировке и
уникальности — так делают покрывающие индексы без раздувания ключа.

### E5

```sql
EXPLAIN ANALYZE SELECT * FROM customers WHERE lower(email) = 'user4242@example.com';
-- Seq Scan: индекс по email не подходит, под ним лежат ОРИГИНАЛЬНЫЕ значения,
-- а планировщик не умеет «обращать» произвольную функцию

-- решение 1: функциональный индекс
CREATE INDEX customers_lower_email_idx ON customers (lower(email));

-- решение 2: не оборачивать колонку функцией (если данные уже нормализованы)
SELECT * FROM customers WHERE email = 'user4242@example.com';

-- решение 3 (архитектурное): хранить email как citext или нормализовать при записи
```

Общий принцип: как только колонка обёрнута в функцию/выражение, обычный индекс
по ней не применим — нужен индекс по тому же выражению (`IMMUTABLE`-функция
обязательна).

### E6

```sql
-- 1) date_trunc → диапазон
WHERE created_at >= '2025-03-01' AND created_at < '2025-04-01'

-- 2) сравнение чисел как текста — почти всегда ошибка проектирования
--    вместо total_amount::text LIKE '1%' пишем нормальный диапазон:
WHERE total_amount >= 1000 AND total_amount < 2000   -- то, что реально имелось в виду
--    если формат важен, спасёт функциональный индекс: CREATE INDEX ... ((total_amount::text))

-- 3) extract(year ...) → диапазон
WHERE created_at >= '2025-01-01' AND created_at < '2026-01-01'

-- 4) арифметику переносим на константную сторону
WHERE created_at > now() - interval '31 days'
```

Sargable (Search ARGument ABLE) — условие, по которому можно спуститься по
индексу. Правило простое: **колонка должна стоять в условии «как есть»**, все
преобразования — на стороне константы. Исключения: функциональный индекс либо
`date_trunc` по индексируемому выражению.

### E7

```sql
EXPLAIN ANALYZE SELECT count(*) FROM products WHERE attributes @> '{"brand":"acme"}';
-- Seq Scan

CREATE INDEX products_attributes_gin      ON products USING gin (attributes);
-- или компактнее, только под оператор @>:
CREATE INDEX products_attributes_pathops  ON products USING gin (attributes jsonb_path_ops);

SELECT indexrelname, pg_size_pretty(pg_relation_size(indexrelid))
FROM pg_stat_user_indexes WHERE relname = 'products';
```

- `jsonb_ops` (по умолчанию) индексирует и ключи, и значения — поддерживает
  `?`, `?|`, `?&`, `@>`, но больше по размеру (на стенде 200 кБ);
- `jsonb_path_ops` хранит хеши путей «ключ+значение» — меньше (168 кБ) и быстрее
  для `@>`, но не умеет искать по существованию ключа (`?`). Если созданы оба,
  планировщик выбирает именно `jsonb_path_ops`.

Если запрос всегда по одному скалярному полю, дешевле B-tree по выражению:

```sql
CREATE INDEX products_brand_idx ON products ((attributes->>'brand'));
SELECT count(*) FROM products WHERE attributes->>'brand' = 'acme';
```

### E8

```sql
CREATE INDEX products_name_trgm_idx ON products USING gin (name gin_trgm_ops);
EXPLAIN ANALYZE SELECT id, name FROM products WHERE name ILIKE '%Ultra 42%';
```

B-tree бесполезен для `%...%`: индекс упорядочен по началу строки, а у нас
неизвестный префикс. `pg_trgm` разбивает строку на триграммы и ищет по ним
(GIN), затем перепроверяет условие (`Recheck Cond`).

Для поиска по префиксу (`LIKE 'Ultra%'`) B-tree работает, но только если
коллация «C» или индекс создан с `text_pattern_ops`:

```sql
CREATE INDEX products_name_prefix_idx ON products (name text_pattern_ops);
SELECT * FROM products WHERE name LIKE 'Ultra%';
```

### E9

```sql
CREATE INDEX products_tags_gin ON products USING gin (tags);
EXPLAIN ANALYZE SELECT count(*) FROM products WHERE tags && ARRAY['sale'];
```

GIN индексирует элементы массива, поддерживает `&&` (пересечение), `@>`
(содержит), `<@`. Если тег один — `tags @> ARRAY['sale']` эквивалентно. На 5 000
строк планировщик может остаться на `Seq Scan` (таблица маленькая, индекс не
даёт выигрыша) — тогда проверь принудительно: `SET enable_seqscan = off;`.
Это, кстати, хороший ответ на вопрос «почему индекс не используется».

### E10

```sql
-- (а) неиспользуемые индексы (не PK/unique, нулевое число сканов)
SELECT s.relname AS table_name,
       s.indexrelname AS index_name,
       s.idx_scan,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS size
FROM pg_stat_user_indexes s
JOIN pg_index i ON i.indexrelid = s.indexrelid
WHERE NOT i.indisunique AND NOT i.indisprimary
  AND s.idx_scan = 0
ORDER BY pg_relation_size(s.indexrelid) DESC;

-- (б) индексы, перекрытые другим по префиксу колонок
-- indkey — это int2vector; сравнивать удобно текстовым представлением
-- ('2' — префикс '2 5'), приведение к int2[] даёт массив с базой 0 и путает срезы
SELECT a.indexrelid::regclass AS redundant,
       b.indexrelid::regclass AS covering,
       a.indrelid::regclass   AS table_name
FROM pg_index a
JOIN pg_index b ON a.indrelid = b.indrelid AND a.indexrelid <> b.indexrelid
JOIN pg_class ca ON ca.oid = a.indexrelid
JOIN pg_class cb ON cb.oid = b.indexrelid
WHERE ca.relam = cb.relam                    -- один метод доступа (btree c btree)
  AND a.indpred IS NULL AND b.indpred IS NULL -- частичные индексы не сравниваем
  AND NOT a.indisprimary AND NOT a.indisunique
  AND b.indkey::text LIKE a.indkey::text || ' %'
ORDER BY 3, 1;

-- (в) размеры индексов
SELECT indexrelname, pg_size_pretty(pg_relation_size(indexrelid)) AS size, idx_scan
FROM pg_stat_user_indexes
ORDER BY pg_relation_size(indexrelid) DESC;
```

В схеме специально оставлены `products_category_id_idx` (полностью перекрыт
`products_category_price_idx`) и `products_cost_idx` (никем не используется).

Важные оговорки для собеседования: `idx_scan` считается с последнего
`pg_stat_reset()`, поэтому «ноль сканов» на свежей статистике ничего не
доказывает; нельзя удалять индексы, обслуживающие ограничения и FK; на репликах
статистика использования своя.

### E11

```sql
EXPLAIN ANALYZE SELECT * FROM customers WHERE city = 'Казань' AND postal_code = '420000';
-- Seq Scan ... rows=123 (оценка) vs actual rows=2500 → промах в 20 раз
```

Планировщик перемножает селективности как независимые: `1/20 * 1/20`, хотя
`city` и `postal_code` связаны 1:1.

```sql
CREATE STATISTICS customers_city_zip (dependencies, ndistinct)
    ON city, postal_code FROM customers;
ANALYZE customers;

EXPLAIN ANALYZE SELECT * FROM customers WHERE city = 'Казань' AND postal_code = '420000';
-- rows=2485 (оценка) vs actual rows=2500 — расхождение меньше процента
```

`dependencies` — функциональные зависимости (город определяет индекс),
`ndistinct` — число уникальных комбинаций (важно для `GROUP BY` по нескольким
колонкам), `mcv` — частые комбинации значений. Смотреть результат:
`SELECT * FROM pg_stats_ext WHERE statistics_name = 'customers_city_zip';`

Почему это важно: заниженная оценка строк ведёт к выбору Nested Loop и
«внезапно» медленным запросам на проде.

### E12

```sql
-- Hash Join (обычно выбирается по умолчанию для массового джойна)
EXPLAIN ANALYZE
SELECT count(*) FROM orders o JOIN customers c ON c.id = o.customer_id;

-- Merge Join (одного enable_hashjoin=off не хватит: planner уйдёт в Nested Loop
-- с Memoize, поэтому отключаем и nestloop)
SET enable_hashjoin = off; SET enable_nestloop = off;
EXPLAIN ANALYZE SELECT count(*) FROM orders o JOIN customers c ON c.id = o.customer_id;
RESET ALL;

-- Nested Loop в чистом виде (без кеша повторных обращений)
SET enable_hashjoin = off; SET enable_mergejoin = off; SET enable_memoize = off;
EXPLAIN ANALYZE SELECT count(*) FROM orders o JOIN customers c ON c.id = o.customer_id;

RESET ALL;
```

Попутно полезное наблюдение: с `enable_hashjoin = off` в плане появляется узел
`Memoize` — кеш результатов внутренней стороны Nested Loop по ключу
(`Cache Key: o.customer_id`). Он резко снижает цену Nested Loop при
повторяющихся значениях ключа, о нём часто спрашивают как о «новом» узле
(PostgreSQL 14+).

Ответ устно:

- **Nested Loop** — для каждой строки внешнего набора ищем совпадения во
  внутреннем. Выигрывает, когда внешних строк мало и по внутренней таблице есть
  индекс. Стоимость ~O(N*M) без индекса, поэтому катастрофичен при ошибке оценки.
- **Hash Join** — строит хеш-таблицу по меньшей стороне в `work_mem`, потом
  проходит большую. Лучший вариант для больших наборов и условия равенства;
  при нехватке `work_mem` разбивается на батчи с записью на диск.
- **Merge Join** — обе стороны отсортированы по ключу, идём слиянием. Хорош,
  когда данные уже отсортированы (индекс) или сортировка нужна всё равно;
  поддерживает `<`/`>` в отличие от Hash Join.

### E13

```sql
CREATE INDEX orders_created_idx ON orders (created_at);
ANALYZE orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT sum(total_amount) FROM orders WHERE created_at >= '2025-01-01' AND created_at < '2025-04-01';
```

```
Bitmap Heap Scan on orders (actual rows=37085.00)
  Recheck Cond: ((created_at >= ...) AND (created_at < ...))
  Heap Blocks: exact=3358
  ->  Bitmap Index Scan on orders_created_idx (actual rows=37085.00)
```

Важная деталь: если тот же запрос написать как `count(*)`, план будет
`Index Only Scan` — heap вообще не нужен, все данные есть в индексе. Битмап
появляется именно тогда, когда за строками надо идти в таблицу (`total_amount`
в индексе нет).

Логика битмапа: строк много и они
разбросаны по таблице; вместо тысяч случайных чтений в порядке индекса
PostgreSQL строит битмап нужных страниц, а потом читает heap **по возрастанию
номеров блоков** — это последовательное чтение вместо случайного.

`Index Scan` выбирается для узкой выборки (мало строк), `Seq Scan` — когда
выборка широкая (>5-10% таблицы). `Recheck Cond` нужен потому, что битмап может
стать «lossy» (при нехватке `work_mem` он хранит не отдельные строки, а целые
страницы) — тогда условие перепроверяется для всех строк страницы. В плане это
видно как `Heap Blocks: exact=... lossy=...`.

### E14

```sql
-- точный ответ: полный проход (Seq Scan / Parallel Seq Scan) — MVCC не хранит
-- готовый счётчик, видимость каждой строки надо проверять
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM big_table;

-- 1) index only scan по узкому индексу вместо чтения всей heap
CREATE INDEX big_table_status_idx ON big_table (status);
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM big_table;   -- после VACUUM

-- 2) приблизительная оценка практически бесплатно
SELECT reltuples::bigint AS approx_rows FROM pg_class WHERE relname = 'big_table';

-- 3) точный счётчик отдельной таблицей/триггером — если нужен «счётчик на морде»
```

Почему count(*) не бесплатный: в MVCC каждая версия строки видна не всем
транзакциям, поэтому нужен проход с проверкой видимости. `reltuples`
обновляется `ANALYZE`/`VACUUM` и может отставать, но для «примерно 1 млн» этого
достаточно.

### E15

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM big_table ORDER BY id LIMIT 20 OFFSET 500000;
-- Limit -> Index Scan using big_table_pkey (actual rows=500020)
-- Buffers: shared read=9844

-- keyset pagination: «после последнего id предыдущей страницы»
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM big_table WHERE id > 500000 ORDER BY id LIMIT 20;
-- Limit -> Index Scan (actual rows=20), Buffers: shared hit=6 read=1
```

Разница на стенде: 9 844 буфера против 7 — то есть тысячекратная.

`OFFSET` не пропускает строки «магически» — он их читает и выбрасывает, поэтому
стоимость линейно растёт со номером страницы. Keyset (cursor) pagination
работает по индексу за постоянное время. Нюансы: нужен уникальный
детерминированный порядок (при сортировке по неуникальной колонке — пара
`(sort_col, id)` и условие `(sort_col, id) > (:last_sort, :last_id)`), и нельзя
прыгнуть на произвольную страницу — только «вперёд/назад».

### E16

```sql
SELECT pg_size_pretty(pg_relation_size('big_table')) AS size_before;

UPDATE big_table SET status = status WHERE id <= 300000;

SELECT n_live_tup, n_dead_tup, last_autovacuum
FROM pg_stat_user_tables WHERE relname = 'big_table';

SELECT pg_size_pretty(pg_relation_size('big_table')) AS size_after_update;
SELECT * FROM pgstattuple('big_table');   -- dead_tuple_percent, free_percent

VACUUM (VERBOSE, ANALYZE) big_table;
SELECT pg_size_pretty(pg_relation_size('big_table')) AS size_after_vacuum;

VACUUM FULL big_table;
SELECT pg_size_pretty(pg_relation_size('big_table')) AS size_after_vacuum_full;
```

Что увидишь: `UPDATE` в PostgreSQL — это всегда новая версия строки, старая
становится «мёртвой», файл вырос примерно вдвое на затронутой части.
Обычный `VACUUM` помечает место как свободное для повторного использования, но
файл не сжимает (размер тот же). `VACUUM FULL` перезаписывает таблицу целиком и
возвращает место ОС, но берёт `ACCESS EXCLUSIVE` — таблица недоступна даже для
чтения, и нужно место под копию. В проде вместо него используют
`pg_repack`/`pg_squeeze` либо настраивают autovacuum агрессивнее
(`autovacuum_vacuum_scale_factor`, `fillfactor` для HOT-обновлений).

### E17

```sql
SET work_mem = '1MB';
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM order_items ORDER BY unit_price DESC;
-- Sort Method: external merge  Disk: ~30MB

SET work_mem = '256MB';
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM order_items ORDER BY unit_price DESC;
-- Sort Method: quicksort  Memory: ~xxx kB

RESET work_mem;
```

`work_mem` выделяется **на каждую операцию сортировки/хеша каждого
соединения**, а не на сессию — поэтому глобально задирать его опасно
(`max_connections * work_mem * количество узлов` = OOM). Практика: умеренный
глобальный `work_mem` + `SET LOCAL work_mem` для тяжёлых отчётных запросов.

### E18

```sql
SELECT round(total_exec_time::numeric, 1) AS total_ms,
       calls,
       round(mean_exec_time::numeric, 3)  AS mean_ms,
       round(100 * total_exec_time / sum(total_exec_time) OVER (), 1) AS pct,
       left(query, 90) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 5;

SELECT calls, round(mean_exec_time::numeric, 3) AS mean_ms, left(query, 90)
FROM pg_stat_statements
ORDER BY calls DESC
LIMIT 5;

SELECT pg_stat_statements_reset();
```

Оптимизировать нужно по `total_exec_time` (суммарное время), а не по `mean`:
запрос на 5 мс, вызываемый 100 000 раз в минуту, съедает больше ресурсов, чем
отчёт на 3 секунды раз в час. Дополнительно смотрят `shared_blks_read`
(дисковые чтения) и `rows`.

---

## F. Транзакции и уровни изоляции

Везде ниже: **S1** — первая сессия, **S2** — вторая.
Открыть: `docker compose exec database psql -U admin -d test`.

### F1

```sql
-- S1
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT balance FROM accounts WHERE id = 1;      -- например 1000.00

-- S2
UPDATE accounts SET balance = balance + 500 WHERE id = 1;   -- autocommit

-- S1 (та же транзакция)
SELECT balance FROM accounts WHERE id = 1;      -- 1500.00 — non-repeatable read
COMMIT;
```

Теперь `REPEATABLE READ`:

```sql
-- S1
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM accounts WHERE id = 1;      -- 1500.00

-- S2
UPDATE accounts SET balance = balance + 500 WHERE id = 1;

-- S1
SELECT balance FROM accounts WHERE id = 1;      -- всё ещё 1500.00 (снимок)
COMMIT;
SELECT balance FROM accounts WHERE id = 1;      -- 2000.00
```

Снимок в `READ COMMITTED` берётся на каждый оператор, в `REPEATABLE READ` — один
на всю транзакцию (на первом операторе). Грязного чтения в PostgreSQL нет ни на
одном уровне: незакоммиченные версии строк просто не видны.

### F2

```sql
-- S1
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM accounts WHERE id = 1;    -- фиксируем снимок

-- S2
UPDATE accounts SET balance = balance + 100 WHERE id = 1;   -- закоммитилось

-- S1
UPDATE accounts SET balance = balance + 200 WHERE id = 1;
-- ERROR: could not serialize access due to concurrent update  (SQLSTATE 40001)
ROLLBACK;
```

Приложение обязано **повторить транзакцию целиком** (retry с backoff), а не
просто повторить упавший запрос: снимок уже устарел. Обычно 3-5 попыток; важно,
чтобы транзакция была идемпотентной. Ошибки для retry: `40001`
(serialization_failure) и `40P01` (deadlock_detected).

### F3

```sql
-- Инвариант: сумма balance двух счетов >= 0. Каждый переводит 600 при сумме 1000.
UPDATE accounts SET balance = 500 WHERE id IN (1, 2);

-- S1
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT sum(balance) FROM accounts WHERE id IN (1, 2);   -- 1000
UPDATE accounts SET balance = balance - 600 WHERE id = 1;  -- ошибка CHECK, если balance<0
-- (для чистоты эксперимента можно использовать -400)

-- S2
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT sum(balance) FROM accounts WHERE id IN (1, 2);   -- 1000 (свой снимок)
UPDATE accounts SET balance = balance - 400 WHERE id = 2;

-- обе COMMIT → каждая «проверила» инвариант по своему снимку,
-- в итоге суммарно списано 800 из 1000 — write skew: конфликта записи нет,
-- строки разные, поэтому 40001 не возникает
```

На `SERIALIZABLE` тот же сценарий:

```sql
-- S1: BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT sum(...); UPDATE ... id = 1;
-- S2: BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT sum(...); UPDATE ... id = 2;
-- S1: COMMIT;  -- ok
-- S2: COMMIT;  -- ERROR: could not serialize access due to read/write dependencies
--                 among transactions (40001)
```

Это и есть SSI (Serializable Snapshot Isolation): PostgreSQL отслеживает
зависимости чтение/запись через предикатные блокировки и отменяет транзакцию,
которая создала «опасную структуру» зависимостей. Уровень `SERIALIZABLE`
не блокирует читателей, но требует retry-логики в приложении.

### F4

```sql
-- Проблема (S1 и S2 по шагам)
-- S1: BEGIN; SELECT balance FROM accounts WHERE id = 1;   -- 1000
-- S2: BEGIN; SELECT balance FROM accounts WHERE id = 1;   -- 1000
-- S1: UPDATE accounts SET balance = 900 WHERE id = 1; COMMIT;
-- S2: UPDATE accounts SET balance = 900 WHERE id = 1; COMMIT;
-- Итог: списали 200, а баланс уменьшился на 100 — lost update.

-- Защита 1: атомарный UPDATE (самое дешёвое, если не нужна логика в приложении)
UPDATE accounts SET balance = balance - 100 WHERE id = 1 AND balance >= 100;
-- проверяем количество затронутых строк: 0 — денег не хватило

-- Защита 2: пессимистичная блокировка
BEGIN;
SELECT balance FROM accounts WHERE id = 1 FOR UPDATE;   -- вторая сессия ждёт
UPDATE accounts SET balance = balance - 100 WHERE id = 1;
COMMIT;

-- Защита 3: оптимистичная блокировка по версии
ALTER TABLE accounts ADD COLUMN version int NOT NULL DEFAULT 0;
UPDATE accounts SET balance = :new_balance, version = version + 1
WHERE id = 1 AND version = :read_version;   -- 0 строк → повторяем операцию
```

`FOR UPDATE` в `READ COMMITTED` перечитывает строку после снятия блокировки
(EvaluatePlanQual), поэтому и работает; в `REPEATABLE READ` вместо ожидания
получишь 40001.

### F5

Внутри транзакции всегда виден **свой** снимок плюс собственные изменения:

- `READ COMMITTED`: `count(*)` увидит вставки других транзакций, закоммиченные
  до начала **этого оператора**;
- `REPEATABLE READ` / `SERIALIZABLE`: не увидит ничего нового до конца
  транзакции — отсюда отсутствие phantom read.

Savepoint:

```sql
BEGIN;
INSERT INTO account_operations (account_id, amount, comment) VALUES (1, -100, 'test');
SAVEPOINT before_risky;
UPDATE accounts SET balance = -1 WHERE id = 1;
-- ERROR: new row for relation "accounts" violates check constraint "accounts_balance_check"
--   дальше любая команда: ERROR 25P02 current transaction is aborted
ROLLBACK TO SAVEPOINT before_risky;
-- транзакция снова рабочая, INSERT сохранён
UPDATE accounts SET balance = balance - 100 WHERE id = 1;
COMMIT;
```

Без savepoint единственный выход после ошибки — `ROLLBACK` всей транзакции.
Именно так работают вложенные транзакции в ORM (`transaction { transaction { } }`
превращается в savepoint). Помни: много savepoint'ов в одной транзакции — это
накладные расходы и рост subtransaction-структур.

### F6

```sql
-- S1
BEGIN;
SELECT 1;    -- и ничего не делаем

-- S2
SELECT pid, state, xact_start, now() - xact_start AS duration,
       backend_xmin, wait_event_type, left(query, 60) AS query
FROM pg_stat_activity
WHERE state <> 'idle' OR state = 'idle in transaction'
ORDER BY xact_start;

-- «сколько мёртвых строк не может убрать VACUUM»
SELECT relname, n_dead_tup FROM pg_stat_user_tables ORDER BY n_dead_tup DESC LIMIT 5;
```

Открытая транзакция удерживает `xmin horizon`: `VACUUM` не имеет права удалять
версии строк, которые могут быть видны этой транзакции. Последствия — bloat
таблиц и индексов, деградация планов, в худшем случае угроза wraparound.
Лечение: `idle_in_transaction_session_timeout`,
`statement_timeout`, мониторинг `pg_stat_activity` по `xact_start`, а также
не открывать транзакцию до обращения к внешним сервисам.

Аварийно: `SELECT pg_cancel_backend(pid)` (отменить запрос),
`pg_terminate_backend(pid)` (убить соединение).

### F7

```sql
CREATE OR REPLACE FUNCTION transfer(p_from int, p_to int, p_amount numeric)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_balance numeric;
BEGIN
    -- блокируем строки в детерминированном порядке (по возрастанию id)
    PERFORM id FROM accounts
     WHERE id IN (p_from, p_to)
     ORDER BY id
     FOR UPDATE;

    SELECT balance INTO v_balance FROM accounts WHERE id = p_from;
    IF v_balance < p_amount THEN
        RAISE EXCEPTION 'Недостаточно средств на счёте %: % < %', p_from, v_balance, p_amount;
    END IF;

    UPDATE accounts SET balance = balance - p_amount, updated_at = now() WHERE id = p_from;
    UPDATE accounts SET balance = balance + p_amount, updated_at = now() WHERE id = p_to;

    INSERT INTO account_operations (account_id, amount, comment)
    VALUES (p_from, -p_amount, 'transfer to ' || p_to),
           (p_to,    p_amount, 'transfer from ' || p_from);
END $$;

SELECT transfer(5, 10, 100);
```

Порядок блокировок критичен: если одна транзакция блокирует счета в порядке
(5, 10), а другая (10, 5), они встретятся в deadlock. Сортировка по id —
самый простой способ его исключить. `PERFORM ... FOR UPDATE` внутри функции
работает в транзакции вызывающего: отдельного `BEGIN` в plpgsql нет, функция
всегда часть внешней транзакции.

### F8

Стандарт SQL определяет 4 уровня через запрещённые аномалии. В PostgreSQL:

| Уровень                             | Dirty read | Non-repeatable | Phantom  | Serialization anomaly |
|-------------------------------------|------------|----------------|----------|-----------------------|
| READ UNCOMMITTED (= READ COMMITTED) | нет        | возможно       | возможно | возможно              |
| READ COMMITTED                      | нет        | возможно       | возможно | возможно              |
| REPEATABLE READ                     | нет        | нет            | нет      | возможно (write skew) |
| SERIALIZABLE                        | нет        | нет            | нет      | нет                   |

- `READ UNCOMMITTED` совпадает с `READ COMMITTED`, потому что MVCC физически не
  показывает незакоммиченные версии — реализовать грязное чтение нечем.
- `REPEATABLE READ` в PostgreSQL сильнее стандарта: он исключает и фантомы
  (снимок на всю транзакцию), это фактически snapshot isolation.
- `SERIALIZABLE` реализован как SSI: не через блокировки чтения, а через
  отслеживание rw-зависимостей; цена — возможные 40001 и память на предикатные
  блокировки (`max_pred_locks_per_transaction`).

---

## G. Блокировки

### G1

```sql
-- S1
BEGIN;
UPDATE accounts SET balance = balance + 1 WHERE id = 5;   -- не коммитим

-- S2
UPDATE accounts SET balance = balance + 1 WHERE id = 5;   -- висит

-- S3 (диагностика)
SELECT blocked.pid            AS blocked_pid,
       blocked.wait_event_type,
       left(blocked.query, 50) AS blocked_query,
       blocking.pid           AS blocking_pid,
       blocking.state         AS blocking_state,
       left(blocking.query, 50) AS blocking_query,
       now() - blocked.query_start AS waiting_for
FROM pg_stat_activity blocked
JOIN LATERAL unnest(pg_blocking_pids(blocked.pid)) AS b(pid) ON true
JOIN pg_stat_activity blocking ON blocking.pid = b.pid
WHERE cardinality(pg_blocking_pids(blocked.pid)) > 0;

-- какие именно блокировки держатся
SELECT locktype, relation::regclass, mode, granted, pid
FROM pg_locks
WHERE relation = 'accounts'::regclass OR locktype = 'transactionid'
ORDER BY pid;
```

Что увидишь: S2 ждёт `Lock / transactionid` — она наткнулась на строку,
заблокированную транзакцией S1, и ждёт её завершения. Обрати внимание: сама
блокировка строки живёт не в памяти, а в заголовке строки (`xmax`), поэтому
`pg_locks` показывает ожидание `transactionid`, а не «row lock» —
количество блокировок строк не ограничено.

### G2

```sql
-- S1
BEGIN;
UPDATE accounts SET balance = balance + 1 WHERE id = 5;

-- S2
BEGIN;
UPDATE accounts SET balance = balance + 1 WHERE id = 10;

-- S1
UPDATE accounts SET balance = balance + 1 WHERE id = 10;   -- ждёт S2

-- S2
UPDATE accounts SET balance = balance + 1 WHERE id = 5;    -- ждёт S1 → deadlock
-- ERROR: deadlock detected
-- DETAIL: Process N waits for ShareLock on transaction ...
```

Лог: `docker compose logs database | grep -A5 deadlock` (у нас включены
`log_lock_waits` и `deadlock_timeout = 1s`).

PostgreSQL не предотвращает deadlock, а обнаруживает его: через
`deadlock_timeout` строит граф ожиданий и убивает одну из транзакций (жертву).
Как избегать: единый порядок блокировок (сортировка по ключу, см. F7), короткие
транзакции, `SELECT FOR UPDATE` сразу на все нужные строки одним запросом с
`ORDER BY`, retry на `40P01`.

### G3

```sql
-- S1
BEGIN;
SELECT id, payload FROM job_queue
WHERE status = 'pending'
ORDER BY priority DESC, id
FOR UPDATE SKIP LOCKED
LIMIT 10;
-- (не коммитим, имитируем обработку)

-- S2 — сразу получает СЛЕДУЮЩИЕ 10 задач, не ждёт
BEGIN;
SELECT id, payload FROM job_queue
WHERE status = 'pending'
ORDER BY priority DESC, id
FOR UPDATE SKIP LOCKED
LIMIT 10;
```

Боевой вариант «взять и сразу пометить» одним запросом:

```sql
WITH picked AS (
    SELECT id FROM job_queue
    WHERE status = 'pending'
    ORDER BY priority DESC, id
    FOR UPDATE SKIP LOCKED
    LIMIT 10
)
UPDATE job_queue q
SET status = 'processing', locked_by = 'worker-1', locked_at = now(), attempts = attempts + 1
FROM picked p
WHERE q.id = p.id
RETURNING q.id, q.payload;
```

Сравнение режимов: обычный `FOR UPDATE` — второй воркер ждёт (очередь
вырождается в последовательную обработку); `NOWAIT` — сразу ошибка
`55P03 lock_not_available`; `SKIP LOCKED` — молча пропускает занятые строки,
что и нужно очереди. Не забудь индекс `(status, priority, id)` — иначе каждый
воркер сканирует всю таблицу.

### G4

```sql
-- lock_timeout: ждём блокировку не дольше 2 секунд
SET lock_timeout = '2s';
-- S1 держит UPDATE строки id=5, здесь получим:
UPDATE accounts SET balance = balance + 1 WHERE id = 5;
-- ERROR: canceling statement due to lock timeout  (55P03)

-- statement_timeout: ограничиваем ОБЩЕЕ время выполнения запроса
SET statement_timeout = '500ms';
SELECT count(*) FROM big_table bt1 JOIN big_table bt2 ON bt1.id = bt2.id;
-- ERROR: canceling statement due to statement timeout  (57014)

RESET lock_timeout; RESET statement_timeout;
```

Перед миграциями нужен именно `lock_timeout` (иногда вместе с
`statement_timeout`): он гарантирует, что `ALTER TABLE` не встанет в очередь на
неопределённое время и не заблокирует всех, кто пришёл после него.
`statement_timeout` от очереди блокировок не спасает — он ограничивает уже
начавшуюся работу.

### G5

```sql
-- S1
BEGIN;
SELECT * FROM big_table LIMIT 1;     -- взял ACCESS SHARE, транзакцию не закрыл

-- S2
ALTER TABLE big_table ADD COLUMN test int;   -- хочет ACCESS EXCLUSIVE, ждёт S1

-- S3
SELECT count(*) FROM big_table;      -- тоже ждёт! хотя S1 читать не мешает

-- диагностика (S4)
SELECT pid, wait_event_type, wait_event, left(query, 60), now() - query_start AS waiting
FROM pg_stat_activity WHERE state = 'active' ORDER BY query_start;
```

Причина: блокировки выдаются в порядке очереди (FIFO). S2 ждёт
`ACCESS EXCLUSIVE`, а S3 запрашивает `ACCESS SHARE`, который **несовместим с
ожидающим** запросом S2 — и встаёт за ним. Один долгий `SELECT` + одна
DDL-команда = полная остановка работы с таблицей. Это самая частая причина
инцидентов при миграциях.

Защита:

```sql
SET lock_timeout = '3s';
ALTER TABLE big_table ADD COLUMN test int;   -- упадёт, но никого не заблокирует
-- и повторить попытку в цикле (retry)
```

### G6

```sql
-- S1
BEGIN;
CREATE INDEX orders_channel_idx ON orders (channel);
-- S2
SELECT mode, granted, relation::regclass FROM pg_locks
WHERE relation = 'orders'::regclass;
-- увидим ShareLock: чтение разрешено, INSERT/UPDATE/DELETE блокируются
ROLLBACK;   -- в S1

-- CONCURRENTLY (нельзя внутри транзакции!)
CREATE INDEX CONCURRENTLY orders_channel_idx ON orders (channel);
-- берёт SHARE UPDATE EXCLUSIVE: запись разрешена, блокируются только
-- другие DDL / VACUUM по этой таблице
```

`CREATE INDEX` = `SHARE` (пишущие ждут), `CREATE INDEX CONCURRENTLY` =
`SHARE UPDATE EXCLUSIVE` (пишущие работают). Цена `CONCURRENTLY`: два прохода по
таблице, дольше по времени, требует ожидания завершения всех старых транзакций,
не работает в транзакции и может оставить `INVALID` индекс при ошибке.

### G7

```sql
-- S1
SELECT pg_try_advisory_lock(42);   -- true, сессионный лок на "ключ" 42
-- S2
SELECT pg_try_advisory_lock(42);   -- false — обработчик уже занят, не ждём

-- посмотреть
SELECT locktype, objid, pid, granted FROM pg_locks WHERE locktype = 'advisory';

-- S1
SELECT pg_advisory_unlock(42);     -- снять вручную

-- транзакционный вариант: снимается автоматически на COMMIT/ROLLBACK
BEGIN;
SELECT pg_try_advisory_xact_lock(42);
COMMIT;
```

Отличия от блокировки строки: advisory lock не привязан к данным (можно
защитить операцию, для которой строки ещё нет — например, «не запускать этот
крон дважды»), не создаёт мёртвых версий строк, живёт до конца сессии
(`pg_advisory_lock`) или транзакции (`..._xact_lock`). Риск: забытый
`unlock` в долгоживущем соединении из пула — поэтому в пулах предпочитают
транзакционный вариант. Ключ можно составить из двух int
(`pg_try_advisory_lock(class_id, object_id)`) либо из хеша строки
(`hashtext('order:' || id)`).

### G8

```sql
-- S1
BEGIN;
INSERT INTO customers (email, full_name, country, segment, registered_at)
VALUES ('race@example.com', 'A', 'RU', 'retail', now());

-- S2 (висит: ждёт, чем закончится S1 — уникальный индекс)
INSERT INTO customers (email, full_name, country, segment, registered_at)
VALUES ('race@example.com', 'B', 'RU', 'retail', now());

-- S1: COMMIT  → S2 падает с 23505 unique_violation
-- S1: ROLLBACK → S2 успешно вставляет
```

С `ON CONFLICT DO NOTHING` вторая сессия так же ждёт (до конца первой
транзакции), но затем не падает, а просто ничего не вставляет. Почему ждёт:
уникальность проверяется по индексу, а видимость конфликтующей строки зависит от
исхода первой транзакции — база не может решить заранее.

Практика: `INSERT ... ON CONFLICT DO UPDATE` (upsert) — атомарен и безопаснее
паттерна «`SELECT` → если нет, `INSERT`», который в конкурентной среде даёт
`unique_violation` либо дубли (если уникального индекса нет).

### G9

Уровни блокировок таблицы (от слабых к сильным) и кто их берёт:

| Режим                  | Кто берёт                                                                | Конфликтует с               |
|------------------------|--------------------------------------------------------------------------|-----------------------------|
| ACCESS SHARE           | `SELECT`                                                                 | только ACCESS EXCLUSIVE     |
| ROW SHARE              | `SELECT ... FOR UPDATE/SHARE`                                            | EXCLUSIVE, ACCESS EXCLUSIVE |
| ROW EXCLUSIVE          | `INSERT`, `UPDATE`, `DELETE`                                             | SHARE и выше                |
| SHARE UPDATE EXCLUSIVE | `VACUUM`, `ANALYZE`, `CREATE INDEX CONCURRENTLY`, `ALTER TABLE VALIDATE` | сам с собой и выше          |
| SHARE                  | `CREATE INDEX` (без CONCURRENTLY)                                        | ROW EXCLUSIVE и выше        |
| SHARE ROW EXCLUSIVE    | `CREATE TRIGGER`, некоторые `ALTER TABLE`                                | почти со всем               |
| EXCLUSIVE              | `REFRESH MATERIALIZED VIEW CONCURRENTLY`                                 | всё кроме ACCESS SHARE      |
| ACCESS EXCLUSIVE       | `ALTER TABLE`, `DROP`, `TRUNCATE`, `REINDEX`, `VACUUM FULL`              | со всем, включая `SELECT`   |

Главный практический вывод: `ACCESS EXCLUSIVE` останавливает даже чтение,
поэтому любые `ALTER TABLE` в проде делают с `lock_timeout` и retry, а тяжёлые
операции — в `CONCURRENTLY`-вариантах.

---

## H. Партиционирование

### H1

```sql
-- pruning работает: читается одна партиция
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM events
WHERE created_at >= '2025-03-01' AND created_at < '2025-04-01';
-- Append -> Seq Scan on events_2025_03 (одна партиция)

-- ломаем pruning: приведение типа колонки
EXPLAIN SELECT count(*) FROM events WHERE created_at::date = '2025-03-15';

-- ломаем: функция от колонки
EXPLAIN SELECT count(*) FROM events WHERE date_trunc('month', created_at) = '2025-03-01';

-- ломаем: OR с условием по другой колонке
EXPLAIN SELECT count(*) FROM events
WHERE (created_at >= '2025-03-01' AND created_at < '2025-04-01') OR customer_id = 42;
```

В «сломанных» вариантах в плане будет `Seq Scan` по всем 14 партициям.
Условие должно быть напрямую по ключу партиционирования и в виде,
сравнимом с границами.

Отдельно: pruning бывает **plan-time** (константы известны при планировании) и
**runtime** (для параметров и `PREPARE`); во втором случае в плане видно
`Subplans Removed: N`.

### H2

```sql
-- в events_default лежат события января 2026 (30 000 строк)
SELECT count(*), min(created_at), max(created_at) FROM events_default;

-- «просто создать партицию» нельзя:
CREATE TABLE events_2026_01 PARTITION OF events
    FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');
-- ERROR: updated partition constraint for default partition "events_default"
--        would be violated by some row

-- правильный порядок: вынести данные из default, создать партицию, вернуть
BEGIN;
ALTER TABLE events DETACH PARTITION events_default;

CREATE TABLE events_2026_01 PARTITION OF events
    FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');

INSERT INTO events (id, customer_id, event_type, created_at, payload)
SELECT id, customer_id, event_type, created_at, payload
FROM events_default
WHERE created_at >= '2026-01-01' AND created_at < '2026-02-01';

DELETE FROM events_default
WHERE created_at >= '2026-01-01' AND created_at < '2026-02-01';

ALTER TABLE events ATTACH PARTITION events_default DEFAULT;
COMMIT;

ANALYZE events;
SELECT count(*) FROM events_2026_01;   -- 30 000
```

Почему нельзя сразу: при создании новой партиции PostgreSQL должен убедиться,
что в `DEFAULT`-партиции нет строк, которые теперь обязаны лежать в новой
партиции — для этого он её сканирует и берёт `ACCESS EXCLUSIVE`. Отсюда
практическое правило: **создавай партиции заранее** (по расписанию), а
`DEFAULT`-партицию держи пустой и мониторь.

### H3

```sql
SELECT count(*) FROM events WHERE created_at < '2025-02-01';   -- ~85 000

ALTER TABLE events DETACH PARTITION events_2025_01;

SELECT count(*) FROM events WHERE created_at < '2025-02-01';   -- 0
SELECT count(*) FROM events_2025_01;                            -- данные целы

-- дальше: выгрузить в архив / положить в холодное хранилище / удалить
-- DROP TABLE events_2025_01;

-- вернуть обратно
ALTER TABLE events ATTACH PARTITION events_2025_01
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
```

`DETACH` — операция уровня каталога, мгновенная, но берёт `ACCESS EXCLUSIVE` на
партиционированную таблицу; на нагруженной базе это микро-простой.
`DETACH CONCURRENTLY` (PG 14+) работает в две фазы без `ACCESS EXCLUSIVE`, но
не может выполняться в транзакции и не поддерживается для `DEFAULT`-партиции.

Именно за это партиционирование и любят: удаление старых данных превращается из
`DELETE` (миллионы мёртвых строк + bloat + autovacuum) в `DETACH` + `DROP`.

При `ATTACH` PostgreSQL проверяет, что данные соответствуют границам; чтобы
избежать сканирования, заранее навешивают `CHECK`-ограничение, совпадающее с
границами партиции.

### H4

```sql
-- вариант «в одну команду»: блокирует все партиции сразу
CREATE INDEX events_customer_created_idx ON events (customer_id, created_at);

-- вариант «по частям», без длинных блокировок:
CREATE INDEX events_cust_created_idx ON ONLY events (customer_id, created_at);
-- индекс создан как INVALID «шаблон», данные не читались

CREATE INDEX CONCURRENTLY events_2025_01_cust_created_idx
    ON events_2025_01 (customer_id, created_at);
ALTER INDEX events_cust_created_idx ATTACH PARTITION events_2025_01_cust_created_idx;
-- ... повторить для каждой партиции

-- когда присоединены индексы всех партиций, родительский становится valid
SELECT indexrelid::regclass, indisvalid FROM pg_index
WHERE indrelid = 'events'::regclass;
```

`CREATE INDEX` на партиционированной таблице нельзя выполнить с
`CONCURRENTLY` — поэтому применяют схему `ON ONLY` + `CONCURRENTLY` на каждой
партиции + `ATTACH PARTITION`. Автоматизируется `DO`-блоком по
`pg_inherits`/`pg_partition_tree`.

### H5

План перевода `big_table` в партиционированную (по кварталам) без долгого
простоя:

```sql
-- 1. новая партиционированная таблица с той же структурой
CREATE TABLE big_table_p (LIKE big_table INCLUDING DEFAULTS INCLUDING CONSTRAINTS)
    PARTITION BY RANGE (created_at);

-- ключ партиционирования обязан входить в PK
ALTER TABLE big_table_p ADD PRIMARY KEY (id, created_at);

-- 2. партиции на весь диапазон + DEFAULT
CREATE TABLE big_table_p_2024q1 PARTITION OF big_table_p
    FOR VALUES FROM ('2024-01-01') TO ('2024-04-01');
-- ... q2, q3, q4, 2025q1..q4 ...
CREATE TABLE big_table_p_default PARTITION OF big_table_p DEFAULT;

-- 3. перенос данных батчами (без одной гигантской транзакции)
INSERT INTO big_table_p (id, ext_id, status, payload, created_at)
SELECT id, ext_id, status, payload, created_at
FROM big_table WHERE id BETWEEN 1 AND 100000;
-- повторять диапазонами; на живой системе — плюс триггер на big_table,
-- который дублирует новые/изменённые строки в big_table_p

-- 4. короткая транзакция переключения
BEGIN;
SET lock_timeout = '3s';
ALTER TABLE big_table   RENAME TO big_table_old;
ALTER TABLE big_table_p RENAME TO big_table;
COMMIT;

-- 5. проверить, синхронизировать «хвост», удалить старую таблицу
```

Альтернатива, когда таблица уже «правильно» устроена: создать
партиционированную таблицу и `ATTACH` старую целиком как одну партицию, а новые
периоды писать в новые партиции — данные вообще не переливаются.

Ключевые ограничения, о которых спрашивают: PK/UNIQUE обязаны включать ключ
партиционирования; `ATTACH` без `CHECK` сканирует таблицу; FK на
партиционированную таблицу поддерживаются с PG 12.

### H6

```sql
CREATE TABLE events_hash (
    id          bigint,
    customer_id int         NOT NULL,
    event_type  text        NOT NULL,
    created_at  timestamptz NOT NULL,
    payload     jsonb       NOT NULL DEFAULT '{}'
) PARTITION BY HASH (customer_id);

CREATE TABLE events_hash_0 PARTITION OF events_hash FOR VALUES WITH (MODULUS 4, REMAINDER 0);
CREATE TABLE events_hash_1 PARTITION OF events_hash FOR VALUES WITH (MODULUS 4, REMAINDER 1);
CREATE TABLE events_hash_2 PARTITION OF events_hash FOR VALUES WITH (MODULUS 4, REMAINDER 2);
CREATE TABLE events_hash_3 PARTITION OF events_hash FOR VALUES WITH (MODULUS 4, REMAINDER 3);

INSERT INTO events_hash (id, customer_id, event_type, created_at, payload)
SELECT id, customer_id, event_type, created_at, payload FROM events LIMIT 200000;

ANALYZE events_hash;

EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM events_hash WHERE customer_id = 42;
-- одна партиция из четырёх

EXPLAIN (ANALYZE, BUFFERS) SELECT count(*) FROM events WHERE customer_id = 42;
-- все партиции: customer_id не ключ партиционирования RANGE-версии
```

HASH уместен, когда нужно равномерно размазать данные и нет естественного
диапазона (например, шардирование по `user_id`), а типовой запрос —
по конкретному значению ключа. Он **не** помогает удалять старые данные и не
даёт pruning по диапазонам, а число партиций менять больно (`MODULUS` меняется
только через пересоздание/`ATTACH`).

### H7

Уникальный индекс в партиционированной таблице физически строится на каждой
партиции отдельно; глобального индекса, охватывающего все партиции, в
PostgreSQL нет. Поэтому уникальность можно гарантировать только если ключ
партиционирования входит в индекс — тогда «одинаковые» значения обязаны попадать
в одну партицию.

Обходные пути: включить ключ партиционирования в PK (`PRIMARY KEY (id,
created_at)` — как в `events`); держать отдельную небольшую таблицу-«реестр»
уникальных значений с обычным unique-индексом и писать в неё в той же
транзакции; генерировать заведомо уникальные значения (UUID, sequence).

Другие ограничения: `ON CONFLICT DO UPDATE` по партиционированной таблице
требует уникального индекса, включающего ключ партиционирования; нельзя
создавать индексы `CONCURRENTLY` на родителе; `UPDATE`, меняющий ключ
партиционирования, физически переносит строку между партициями (это `DELETE` +
`INSERT`); триггеры и RLS настраиваются с оглядкой на наследование.

### H8

```sql
CREATE OR REPLACE FUNCTION create_events_partition(p_month date)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_start date := date_trunc('month', p_month)::date;
    v_end   date := (date_trunc('month', p_month) + interval '1 month')::date;
    v_name  text := format('events_%s', to_char(v_start, 'YYYY_MM'));
BEGIN
    IF EXISTS (SELECT 1 FROM pg_class WHERE relname = v_name) THEN
        RETURN format('партиция %s уже существует', v_name);
    END IF;

    EXECUTE format(
        'CREATE TABLE %I PARTITION OF events FOR VALUES FROM (%L) TO (%L)',
        v_name, v_start, v_end
    );
    RETURN format('создана партиция %s [%s, %s)', v_name, v_start, v_end);
END $$;

SELECT create_events_partition('2026-02-10');   -- создаст events_2026_02
SELECT create_events_partition('2026-02-01');   -- сообщит, что уже есть
```

`format` с `%I`/`%L` вместо конкатенации — защита от SQL-инъекции в динамическом
DDL. В проде такую функцию вызывают по расписанию (pg_cron / внешний планировщик)
на 1-2 месяца вперёд, а заодно детачат старые партиции.

---

## I. Миграции без простоя

### I1

```sql
\timing on
ALTER TABLE big_table ADD COLUMN note text DEFAULT 'x' NOT NULL;
-- Time: 42.202 ms на 1 млн строк — таблица не перезаписывалась
```

С PostgreSQL 11 значение по умолчанию для существующих строк хранится в
каталоге (`pg_attribute.atthasmissing` / `attmissingval`), таблица не
перезаписывается — только `ACCESS EXCLUSIVE` на время изменения каталога.
До 11-й версии `ADD COLUMN ... DEFAULT` перезаписывал всю таблицу (переписывание
каждой строки + двойной объём на диске).

Полная перезапись сохранилась там, где значение не константа:

```sql
-- volatile default: каждая строка получает своё значение → rewrite
ALTER TABLE big_table ADD COLUMN uid uuid DEFAULT gen_random_uuid();
-- и точно так же ALTER COLUMN TYPE с несовместимым типом, ADD COLUMN с
-- generated stored, SET NOT NULL без подготовленного CHECK (сканирование)
```

Безопасный паттерн для «тяжёлого» дефолта: добавить nullable-колонку без
дефолта → backfill батчами → потом (при необходимости) `SET DEFAULT` и
`SET NOT NULL` через `CHECK NOT VALID`.

### I2

```sql
-- 1) быстрое ограничение без проверки: ACCESS EXCLUSIVE, но мгновенно
ALTER TABLE big_table
    ADD CONSTRAINT big_table_status_not_null CHECK (status IS NOT NULL) NOT VALID;

-- 2) проверка данных: SHARE UPDATE EXCLUSIVE — чтение и запись работают
ALTER TABLE big_table VALIDATE CONSTRAINT big_table_status_not_null;

-- 3) собственно NOT NULL: PG 12+ использует валидный CHECK и НЕ сканирует таблицу
ALTER TABLE big_table ALTER COLUMN status SET NOT NULL;

-- 4) теперь CHECK можно убрать
ALTER TABLE big_table DROP CONSTRAINT big_table_status_not_null;
```

Замеры на стенде (1 млн строк): `ADD CONSTRAINT ... NOT VALID` — 1.4 мс,
`VALIDATE CONSTRAINT` — 60 мс (под слабой блокировкой), `SET NOT NULL` — 0.5 мс,
`DROP CONSTRAINT` — 0.3 мс. Под `ACCESS EXCLUSIVE` таблица находится только на
миллисекундных шагах.

Без этого трюка `SET NOT NULL` сканирует всю таблицу под `ACCESS EXCLUSIVE`.
Смысл в том, что долгий шаг (`VALIDATE`) идёт под слабой блокировкой, а под
сильной выполняются только мгновенные операции с каталогом.

### I3

```sql
CREATE INDEX CONCURRENTLY big_table_created_at_idx ON big_table (created_at);

-- если прервать (Ctrl+C) или получить ошибку — остаётся невалидный индекс
SELECT c.relname, i.indisvalid, i.indisready
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE NOT i.indisvalid;

-- лечение: удалить и создать заново
DROP INDEX CONCURRENTLY big_table_created_at_idx;
CREATE INDEX CONCURRENTLY big_table_created_at_idx ON big_table (created_at);
-- либо REINDEX INDEX CONCURRENTLY big_table_created_at_idx;
```

Почему нельзя в транзакции: `CONCURRENTLY` делает несколько фаз и между ними
должен коммитить, ожидая завершения всех транзакций, начатых раньше. Два прохода
нужны, чтобы (1) построить индекс по снимку и (2) добрать строки, изменённые за
время построения. Невалидный индекс не используется планировщиком, но **тратит
ресурсы на поддержание при записи** — забытые `INVALID` индексы надо чистить,
это популярный вопрос на собеседовании.

### I4

```sql
-- 1) увеличение длины varchar / text → varchar(N) с достаточным N: без rewrite
--    (проверка «влезает ли» всё равно требует сканирования под ACCESS EXCLUSIVE)
ALTER TABLE big_table ALTER COLUMN status TYPE varchar(20);

-- 2) int → bigint: смена размера типа = полная перезапись таблицы и индексов
--    на большой таблице в проде так делать нельзя
```

Безопасный сценарий смены типа без простоя:

```sql
-- шаг 1: новая колонка (мгновенно)
ALTER TABLE big_table ADD COLUMN status_new varchar(20);

-- шаг 2: синхронизация новых записей
CREATE OR REPLACE FUNCTION big_table_sync_status() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.status_new := NEW.status;
    RETURN NEW;
END $$;

CREATE TRIGGER big_table_sync_status_trg
    BEFORE INSERT OR UPDATE ON big_table
    FOR EACH ROW EXECUTE FUNCTION big_table_sync_status();

-- шаг 3: backfill батчами (см. I6)
-- шаг 4: NOT NULL через CHECK NOT VALID (см. I2), индексы CONCURRENTLY
-- шаг 5: короткая транзакция с переименованием колонок + удаление триггера
BEGIN;
SET lock_timeout = '3s';
ALTER TABLE big_table RENAME COLUMN status     TO status_old;
ALTER TABLE big_table RENAME COLUMN status_new TO status;
COMMIT;
-- шаг 6: позже DROP COLUMN status_old
```

### I5

Схема expand → migrate → contract (три деплоя, приложение не падает):

1. **Expand.** `ALTER TABLE ... ADD COLUMN body <type>` + триггер, который
   синхронизирует `payload` ↔ `body` в обе стороны. Код пока пишет и читает
   `payload`.
2. **Migrate.** Backfill старых строк батчами. Деплой кода, который читает
   `body` (с fallback на `payload`) и пишет в обе колонки.
3. **Contract.** Деплой кода, который использует только `body`. Затем удалить
   триггер и `ALTER TABLE ... DROP COLUMN payload`.

Простое `ALTER TABLE ... RENAME COLUMN` — мгновенная операция, но она мгновенно
ломает старую версию кода: между применением миграции и завершением
раскатки поды с прежним кодом получают `column does not exist`. Альтернатива для
чтения — совместимая `VIEW` со старым именем колонки (но тогда нужно, чтобы
приложение работало через view, а `INSERT`/`UPDATE` требуют
`INSTEAD OF`-триггеров или обновляемого view).

Ключевое правило: **сначала совместимая схема, потом код, потом удаление
старого**; каждый шаг обратим.

### I6

```sql
DO $$
DECLARE
    v_batch      int    := 10000;
    v_min_id     bigint;
    v_max_id     bigint;
    v_from       bigint;
    v_updated    bigint := 0;
    v_started    timestamptz := clock_timestamp();
BEGIN
    SELECT min(id), max(id) INTO v_min_id, v_max_id FROM big_table;
    v_from := v_min_id;

    WHILE v_from <= v_max_id LOOP
        UPDATE big_table
        SET note = 'status:' || status
        WHERE id >= v_from AND id < v_from + v_batch
          AND note IS DISTINCT FROM 'status:' || status;   -- идемпотентность

        v_updated := v_updated + 1;
        v_from    := v_from + v_batch;

        RAISE NOTICE 'батч % / %, прошло %',
            v_from, v_max_id, clock_timestamp() - v_started;
    END LOOP;
END $$;
```

Важное замечание: `DO`-блок целиком выполняется в **одной** транзакции, поэтому
в реальном проде backfill гоняют из внешнего скрипта (или через `pg_cron`,
`dblink`, отдельные вызовы функции), где каждый батч — отдельная транзакция с
паузой между батчами.

Почему один большой `UPDATE` плох: одна долгая транзакция удерживает xmin
horizon (VACUUM не может чистить), создаёт миллионы мёртвых строк за раз, надолго
блокирует обновляемые строки, раздувает WAL и может «положить» репликацию по
лагу. Батчи по 1-10k строк с паузами — стандарт.

Условие `note IS DISTINCT FROM ...` делает скрипт перезапускаемым: повторный
прогон не переписывает уже обновлённые строки (и не порождает мёртвые версии).

### I7

```sql
-- шаг 0: посмотреть текущий FK
SELECT conname FROM pg_constraint
WHERE conrelid = 'order_items'::regclass AND contype = 'f';

ALTER TABLE order_items DROP CONSTRAINT order_items_order_id_fkey;

-- шаг 1: добавить без проверки существующих строк — мгновенно,
-- но ACCESS EXCLUSIVE на обе таблицы (делаем с lock_timeout)
SET lock_timeout = '3s';
ALTER TABLE order_items
    ADD CONSTRAINT order_items_order_id_fkey
    FOREIGN KEY (order_id) REFERENCES orders (id) ON DELETE CASCADE NOT VALID;

-- шаг 2: долгая проверка под слабой блокировкой
ALTER TABLE order_items VALIDATE CONSTRAINT order_items_order_id_fkey;

SELECT convalidated FROM pg_constraint WHERE conname = 'order_items_order_id_fkey';
```

`NOT VALID` означает «новые строки проверяем, старые не проверяли».
`VALIDATE CONSTRAINT` берёт `SHARE UPDATE EXCLUSIVE` на дочернюю таблицу и
`ROW SHARE` на родительскую — запись продолжает работать. И не забывай индекс на
дочерней колонке: без `order_items(order_id)` каждый `DELETE`/`UPDATE` родителя
приводит к полному сканированию дочерней таблицы.

### I8

Чек-лист безопасной миграции:

1. Каждая миграция обратно совместима с текущим кодом (expand/contract).
2. Перед DDL: `SET lock_timeout = '3s'` (и по вкусу `statement_timeout`), а
   вокруг — retry с backoff. Никогда не ждать блокировку бесконечно.
3. Не смешивать в одной транзакции быстрый DDL и долгие операции
   (`VALIDATE`, backfill): сильная блокировка держится до `COMMIT`.
4. `CREATE INDEX CONCURRENTLY`, `DROP INDEX CONCURRENTLY`,
   `ALTER TABLE ... DETACH PARTITION CONCURRENTLY`, `VACUUM`,
   `REINDEX CONCURRENTLY` — **нельзя** в транзакции; значит миграционный
   инструмент должен уметь запускать шаг вне транзакции.
5. Долгие транзакции и открытые курсоры со стороны приложения — враг миграции:
   DDL встанет в очередь и заблокирует всех за собой (см. G5).
6. Backfill — батчами, идемпотентно, с контролем лага репликации.
7. Порядок деплоя: сначала совместимая схема → потом код → потом удаление
   старых объектов (отдельным релизом, когда откат уже не нужен).
8. Опасные операции, требующие отдельного плана: смена типа колонки,
   `SET NOT NULL` без подготовки, добавление `DEFAULT` с volatile-выражением,
   `VACUUM FULL`, `REINDEX` без `CONCURRENTLY`, `TRUNCATE`.
9. На репликах DDL приезжает по WAL: `CREATE INDEX` на мастере даст
   блокировку и на standby (конфликт с запросами: `max_standby_streaming_delay`).
10. Проверить миграцию на копии прода с реальным объёмом и замерить время; иметь
    план откатa (`DOWN`-миграция или скрипт).

---

## J. Устные вопросы — краткие тезисы

Ниже — «скелет» правильного ответа. На собеседовании разворачивай примерами со
стенда.

1. **MVCC.** Каждая строка хранит `xmin` (транзакция-создатель) и `xmax`
   (транзакция-удалитель) в заголовке версии. `UPDATE` = новая версия + `xmax`
   у старой. Видимость определяется снимком (`snapshot`) и статусом транзакций
   в `pg_xact`/`clog`. Читатели не блокируют писателей и наоборот.
2. **VACUUM** удаляет мёртвые версии, обновляет visibility map и FSM, замораживает
   старые транзакции. `VACUUM FULL` перезаписывает таблицу целиком под
   `ACCESS EXCLUSIVE` (место возвращается ОС). Autovacuum срабатывает по порогам
   `autovacuum_vacuum_threshold` + `scale_factor`.
3. **Wraparound.** Счётчик transaction id 32-битный; если старые версии не
   заморозить, база рискует «увидеть будущее» как прошлое. При приближении к
   лимиту PostgreSQL начинает агрессивный autovacuum, затем запрещает запись.
   Мониторить `age(datfrozenxid)`.
4. **HOT-update** — обновление, при котором новая версия строки помещается в ту
   же страницу и не меняет ни одной проиндексированной колонки: индексы не
   обновляются, мусор чистится микро-вакуумом на странице. Не работает, если
   меняется индексируемая колонка или в странице нет места (`fillfactor`
   ниже 100 оставляет запас).
5. **B-tree** — сбалансированное дерево, высота 3-4 даже для миллиардов строк;
   поиск = спуск по дереву (O(log n)) + чтение листовой страницы, листья связаны
   в двусторонний список (поэтому дёшевы диапазоны и `ORDER BY`).
6. **Индекс не используется**, когда: условие не sargable (функция над
   колонкой); типы не совпадают; выборка слишком широкая и Seq Scan дешевле;
   статистика устарела; таблица маленькая; порядок колонок в составном индексе
   не подходит; `LIKE '%...%'` без trgm; частичный индекс не покрывает условие;
   `enable_indexscan = off`; индекс невалидный.
7. **Seq Scan быстрее**, когда нужно значительная часть таблицы: последовательное
   чтение дешевле случайного (`seq_page_cost` 1.0 против `random_page_cost` 4.0),
   плюс возможен parallel seq scan и не нужен доступ к heap по одной строке.
8. **Selectivity** — доля строк, проходящих условие; **cardinality** — оценка
   количества строк на выходе узла. Источник — `pg_statistic`: `n_distinct`,
   most common values, гистограммы, корреляция; наполняется `ANALYZE`.
   Расширенная статистика — `CREATE STATISTICS`.
9. **Index Scan** — по индексу и сразу в heap за строкой; **Index Only Scan** —
   всё нужное есть в индексе, heap не читаем (если страница all-visible);
   **Bitmap Index Scan** — собираем битмап страниц по одному или нескольким
   индексам, затем читаем heap по порядку блоков.
10. **Visibility map** — битовая карта страниц «в этой странице все версии видны
    всем». Обновляется `VACUUM`, нужна для `Index Only Scan` и ускоряет `VACUUM`.
11. **EXPLAIN.** `cost=start..total` в абстрактных единицах (1.0 =
    последовательное чтение страницы), `rows` — оценка, `actual rows` — факт,
    `loops` — сколько раз узел выполнялся (умножай `actual time` на `loops`),
    `Buffers: shared hit` — попадания в кеш, `read` — чтения. Смотреть на
    расхождение оценки и факта — главный диагностический признак.
12. **Join'ы**: Nested Loop (мало внешних строк + индекс внутри), Hash Join
    (большие наборы, равенство, помещается в `work_mem`), Merge Join (данные
    отсортированы или сортировка нужна всё равно, поддерживает неравенства).
13. **work_mem** — лимит памяти на одну операцию сортировки/хеша; при нехватке
    операция уходит на диск (`external merge Disk`, `Batches > 1`). Считается на
    операцию × соединение, поэтому «поставить 1 ГБ глобально» = OOM.
14. **Уровни изоляции** — см. таблицу в F8; `SERIALIZABLE` в PostgreSQL — это
    SSI: отслеживание rw-зависимостей вместо блокировок чтения, требует retry на
    40001.
15. **Deadlock** — циклическое ожидание. Обнаруживается по таймауту
    (`deadlock_timeout`, по умолчанию 1s) построением графа ожиданий; жертва
    получает `40P01`. Профилактика: единый порядок блокировок, короткие
    транзакции, блокировать всё нужное сразу.
16. **Оптимистичная** блокировка (версия/`updated_at`, проверка при `UPDATE`) —
    когда конфликты редки; **пессимистичная** (`FOR UPDATE`) — когда конфликты
    частые и повтор дорог (деньги, склад).
17. `FOR UPDATE` — полная блокировка строки; `FOR NO KEY UPDATE` — то же, но
    разрешает FK-ссылки (её берёт обычный `UPDATE` неключевых колонок);
    `FOR SHARE` — разделяемая, читать можно, менять нет; `FOR KEY SHARE` —
    самая слабая, защищает только ключ (её берут проверки FK). Разные режимы
    нужны, чтобы вставка дочерней строки не блокировала обновление родителя.
18. **SKIP LOCKED** пропускает заблокированные строки вместо ожидания —
    основа очередей на БД: `SELECT ... FOR UPDATE SKIP LOCKED LIMIT n` +
    пометка статуса, всё в одной транзакции.
19. **Advisory locks** — блокировки по произвольному числовому ключу, не
    связанные с данными; нужны для «одна операция во всём кластере»
    (крон, импорт). Сессионные и транзакционные варианты.
20. **ADD COLUMN на 100 ГБ**: без дефолта или с константным дефолтом (PG 11+) —
    мгновенно, только `ACCESS EXCLUSIVE` на каталог; с volatile-дефолтом или
    сменой типа — полная перезапись (часы, двойной объём). Опасность не в самой
    операции, а в ожидании блокировки за долгим запросом (см. G5).
21. **Индекс в прод** — `CREATE INDEX CONCURRENTLY`, вне транзакции, с
    мониторингом; после — проверить `indisvalid` и `pg_stat_user_indexes`.
22. **Партиционирование существующей таблицы** — см. H5: новая
    партиционированная таблица + триггер синхронизации + backfill батчами +
    короткое переименование; или `ATTACH` старой таблицы как первой партиции.
23. **Партиционирование помогает**, когда: данные удаляются/архивируются
    периодами (`DETACH` вместо `DELETE`), запросы всегда содержат ключ
    партиционирования, нужны раздельные обслуживание/tablespace. **Вредит**,
    когда партиций сотни и запросы идут без ключа: растёт время планирования,
    ломается `Index Only Scan` по всей таблице, нельзя глобальный unique.
24. **Партиционирование vs шардирование**: партиционирование — внутри одного
    сервера (одна БД, планировщик знает обо всех партициях); шардирование —
    данные на разных серверах, маршрутизацию делает приложение или прокси
    (Citus, pg_shard), появляются распределённые транзакции и кросс-шардовые
    join'ы.
25. **WAL** — журнал предзаписи: изменение сначала попадает в WAL, потом в
    файлы данных; обеспечивает durability и восстановление. Чекпоинт скидывает
    грязные страницы и позволяет обрезать WAL. `full_page_writes` защищает от
    частично записанных страниц, увеличивая объём WAL.
26. **TOAST** — вынос больших значений (>~2 КБ) в отдельную таблицу со сжатием;
    прозрачен для запросов, но `SELECT *` по TOAST-колонкам дорог, а обновление
    большого значения = перезапись всей TOAST-цепочки.
27. **Репликация**: асинхронная (по умолчанию) — быстро, но возможна потеря
    последних транзакций; синхронная (`synchronous_commit = on` +
    `synchronous_standby_names`) — коммит ждёт подтверждения реплики.
    `hot_standby_feedback = on` сообщает мастеру о снимках реплики, чтобы VACUUM
    не удалял нужные версии (ценой bloat на мастере).
28. **Logical replication** — репликация на уровне логических изменений
    (публикации/подписки), позволяет реплицировать отдельные таблицы, между
    разными мажорными версиями — основной инструмент апгрейдов и миграций
    без простоя.
29. **Index bloat** — раздувание из-за частых обновлений/удалений. Диагностика:
    `pgstattuple`/`pgstatindex`, отношение размера индекса к таблице,
    готовые запросы из wiki. Лечение: `REINDEX INDEX CONCURRENTLY`.
30. **Materialized view** физически хранит результат (нужен `REFRESH`), обычная
    view — просто сохранённый запрос. `REFRESH MATERIALIZED VIEW CONCURRENTLY`
    не блокирует чтение, но требует уникального индекса и работает дольше.
31. **Пул соединений**: каждое соединение в PostgreSQL — процесс (память,
    переключение контекста). 1000 соединений = деградация из-за конкуренции за
    буферы и блокировки; правильно — пул (pgbouncer, pool в приложении) с
    размером порядка `2-4 × CPU` + запас, и transaction pooling.
32. **Prepared statements**: после 5 выполнений PostgreSQL может перейти на
    generic plan, который не учитывает конкретные параметры — «внезапно»
    плохой план для перекошенных данных. Управление —
    `plan_cache_mode = force_custom_plan`.
33. **OFFSET** читает и выбрасывает строки — стоимость линейно растёт;
    правильно — keyset pagination по индексированному уникальному порядку.
34. **Нормальные формы** до 3NF: атомарность, зависимость от всего ключа,
    отсутствие транзитивных зависимостей. Денормализуют сознательно, когда
    нужен ускоренный чтение-путь (агрегаты, счётчики, витрины) и есть механизм
    поддержания консистентности (триггеры, materialized view, пересчёт).
35. **`SELECT *`**: лишний трафик и чтение TOAST; ломается при изменении схемы;
    мешает `Index Only Scan`; неявные зависимости в коде; ORM тянет ненужные
    поля.
36. **UUID vs bigserial**: случайный UUIDv4 портит локальность вставки в B-tree
    (случайные страницы, больше WAL и bloat), занимает 16 байт против 8;
    bigserial компактен и вставляется в конец индекса. Компромиссы — UUIDv7 /
    ULID (упорядоченные по времени).
37. **TRUNCATE vs DELETE**: `TRUNCATE` — DDL-подобная операция, мгновенная,
    берёт `ACCESS EXCLUSIVE`, не пишет каждую строку в WAL, не запускает
    `ROW`-триггеры, сбрасывает файлы; но транзакционен (можно откатить) и
    требует `CASCADE` при FK. `DELETE` — построчно, MVCC-мусор, триггеры
    работают, место освобождает только VACUUM.
38. **CTE optimization fence**: до PG 12 `WITH` всегда материализовался;
    с 12 однократно используемые CTE инлайнятся, есть
    `MATERIALIZED`/`NOT MATERIALIZED`. Осторожно при миграции запросов со
    старых версий: план может измениться в обе стороны.
39. **Тяжёлые запросы без APM**: `pg_stat_statements` (по `total_exec_time`),
    `log_min_duration_statement` + анализ логов (pgBadger), `auto_explain` для
    планов медленных запросов, `pg_stat_activity` в момент проблемы,
    `pg_stat_user_tables`/`pg_statio_*` для seq scan'ов и I/O.
40. **База «легла» после деплоя**: смотреть `pg_stat_activity`
    (какие запросы активны, ждут ли блокировок), `pg_stat_statements` до/после,
    искать новый запрос без индекса или изменившийся план; проверить долгие
    транзакции и блокировки; краткосрочно — отключить фичу/поднять лимиты,
    добавить индекс `CONCURRENTLY`; затем разбор в стиле postmortem.

---

## K. PHP + PostgreSQL — тезисы ответов

Примеры даны на Laravel/Eloquent и Doctrine, но суть не зависит от фреймворка.

### ORM и запросы

**K1. N+1.** Один запрос за списком + по одному запросу на связь каждой строки:
101 запрос вместо 2. Обнаружение: query log / Debugbar / Telescope,
`Doctrine\DBAL\Logging`, в тестах — счётчик запросов
(`assertQueryCount`), в проде — `pg_stat_statements` (один и тот же запрос с
огромным `calls`). Решения: eager loading (`with('customer')`,
`fetch="EAGER"`/`setFetchMode`), `JOIN` с выборкой нужных полей, либо один
запрос по списку id и склейка в памяти. Когда хуже: eager loading тянет данные,
которые не нужны (или «взрывает» результат декартовым произведением при
нескольких `hasMany` — тогда лучше отдельные запросы, что Eloquent и делает
через `WHERE IN`).

**K2. Цикл `save()`.** 100 000 отдельных `UPDATE`, каждый — отдельная сеть,
парсинг, план, WAL и, если без транзакции, отдельный коммит с fsync. Правильно:
одна транзакция на батч (1 000-10 000 строк), массовая вставка
(`INSERT ... VALUES (...), (...)` — `insert()` в Laravel,
`COPY` через `pg_copy_from`/`\copy` для реально больших объёмов), либо один
`UPDATE ... FROM (VALUES ...)` / `ON CONFLICT DO UPDATE` вместо цикла. Не
забыть, что `save()` тянет события/observers и валидацию — на массовых
операциях они не вызываются, это надо учитывать осознанно.

**K3. Миллион строк в PHP.** `chunk`/`chunkById` — это отдельные запросы с
`LIMIT/OFFSET` (или `WHERE id > :last`, что правильнее: `chunkById` не ломается
при изменении данных между батчами). `cursor`/`lazy` — один запрос с
построчным чтением: в PDO по умолчанию результат буферизуется на клиенте, а с
`PDO::PGSQL_ATTR_DISABLE_PREPARES`/серверным курсором можно читать порциями;
память экономится, но соединение занято до конца обхода, а транзакция (если
открыта) остаётся долгой — то есть тормозит `VACUUM`. На практике для отчётов
берут keyset pagination батчами, для стриминга — курсор с коротким временем
жизни.

**K4. Hydration** — превращение строк результата в объекты сущностей: аллокации,
рефлексия/сеттеры, регистрация в identity map, ленивые прокси для связей. На
десятках тысяч строк это часто дороже самого SQL. Для отчётов и экспортов берут
`->toBase()`/массивы (`ARRAY`/`SCALAR` hydration в Doctrine, `DB::select`,
`->get()` на query builder) — сущности нужны там, где есть бизнес-логика и
изменение состояния.

**K5. Identity map** — кеш «одна сущность на id внутри EntityManager»: повторный
`find()` не идёт в базу и возвращает тот же объект. **Unit of work** копит
изменения и на `flush()` вычисляет набор `INSERT/UPDATE/DELETE`, упорядочивая их
по зависимостям — отсюда «неожиданные» запросы (каскады, изменения в связях,
`preFlush`-хуки). Смотреть: SQL-логгер, `getUnitOfWork()->computeChangeSets()`,
профайлер Symfony. Важный практический вывод: долгоживущий EntityManager в
воркере течёт по памяти — нужен `clear()` между итерациями.

**K6. Выборка всех колонок.** Лишний трафик, чтение TOAST для больших текстовых
полей, невозможность `Index Only Scan`, лишняя hydration, риск сломаться при
изменении схемы. Ограничивать поля стоит на «широких» таблицах и в списках; для
сущностей с blob/`text`-полями это даёт кратную разницу. Но осторожно с частично
загруженными сущностями в ORM — запись такого объекта может затереть данные.

**K7. Реальный SQL и план.** Query log (`DB::listen`, `DB::enableQueryLog`),
Debugbar/Telescope, Doctrine SQL logger, `->toSql()` + биндинги. Затем тот же
запрос руками: `EXPLAIN (ANALYZE, BUFFERS)`. План может отличаться, потому что
из приложения запрос часто идёт как **prepared statement с параметрами**:
planner не видит конкретных значений и может выбрать generic plan (см. J32), а
также влияют `SET`-параметры сессии, роль (RLS) и прогретость кеша. Проверять
честно: `PREPARE ... EXECUTE` или `EXPLAIN` с параметрами через
`plan_cache_mode`.

**K8. Пагинация.** `count(*)` по всей таблице с фильтрами — полный проход;
`OFFSET 100000` читает и выбрасывает строки (см. E15). Продукту предлагают:
бесконечную прокрутку / «дальше» на keyset pagination, приблизительный счётчик
(`reltuples`, оценка планировщика через `EXPLAIN`), кеш счётчика на короткое
время, ограничение вроде «показываем первые 1 000 результатов — уточните
фильтры». Точный `count` оставляют для узких выборок с индексом.

### Соединения и PHP-FPM

**K9. Модель PHP-FPM.** Каждый воркер обрабатывает запрос синхронно и открывает
своё соединение с базой (обычно лениво, при первом запросе к БД), закрывая в
конце запроса. Общего пула, как в Java/Go, нет. При 200 воркерах и
`max_connections = 100` часть запросов получит
`FATAL: sorry, too many connections`, причём под нагрузкой — лавинообразно.
Считать надо совокупно: воркеры web × количество серверов + воркеры очередей +
крон + миграции + мониторинг. Решения: pgbouncer, снижение числа воркеров
(они всё равно ограничены CPU), разделение пулов по типам нагрузки.

**K10. Persistent connections** (`PDO::ATTR_PERSISTENT`) переиспользуют
TCP-соединение между запросами воркера: экономят рукопожатие, но переносят
состояние — незакрытая транзакция «в наследство», временные таблицы,
`SET`-переменные, advisory locks, prepared statements. При падении PHP посреди
транзакции соединение возвращается в пул «грязным». Поэтому в проде обычно
предпочитают pgbouncer вместо persistent, а если используют — обязательно
сбрасывают состояние (`DISCARD ALL`) и следят за таймаутами.

**K11. pgbouncer.**
- *session pooling* — соединение отдаётся клиенту на всю сессию: безопасно,
  экономия минимальная;
- *transaction pooling* — соединение выдаётся на время транзакции: основной
  режим для PHP, даёт максимум экономии;
- *statement pooling* — на один запрос, транзакции с несколькими запросами
  невозможны.

В transaction pooling ломается всё, что живёт в сессии: серверные prepared
statements (лечится `max_prepared_statements` в новых версиях pgbouncer или
`PDO::ATTR_EMULATE_PREPARES = true`), `SET`/`SET LOCAL` вне транзакции,
сессионные advisory locks, `LISTEN/NOTIFY`, серверные курсоры вне транзакции,
временные таблицы. Отсюда правило: в pgbouncer использовать
`pg_advisory_xact_lock`, а не сессионный вариант.

**K12. «Too many connections» и обрывы.** Приложение должно быстро отдавать 503 с
понятным сообщением, а не копить очередь; полезны circuit breaker и
health-check, который не съедает соединение. Retry на уровне соединения
безопасен только для запросов вне транзакции и идемпотентных операций: если
разрыв случился после отправки `COMMIT`, приложение не знает, применилась
транзакция или нет — поэтому операции с деньгами делают идемпотентными
(уникальный ключ операции), чтобы повтор был безопасен.

**K13. Таймауты.** `statement_timeout` — предел на выполнение запроса,
`lock_timeout` — на ожидание блокировки,
`idle_in_transaction_session_timeout` — защита от забытых открытых транзакций.
Правильно задавать их дифференцированно: короткие для веб-запросов (например
`statement_timeout = 5s`), большие для отчётов и воркеров, отдельные — для
миграций. Способы: `options` в DSN, `SET` при старте соединения (`ALTER ROLE ...
SET`, отдельная роль для отчётов), `SET LOCAL` внутри транзакции. Глобально
маленький `statement_timeout` убьёт бэкапы, миграции и `VACUUM`-подобные задачи.

### Транзакции в коде

**K14. Вложенные транзакции.** Настоящих вложенных транзакций в PostgreSQL нет:
фреймворки считают уровень вложенности и на втором и далее уровне делают
`SAVEPOINT`, а «откат вложенной транзакции» — это `ROLLBACK TO SAVEPOINT`.
Практические следствия: коммит внутренней транзакции ничего не фиксирует
физически (данные станут видны только после внешнего `COMMIT`); ошибка,
пойманная снаружи без savepoint, оставляет транзакцию в состоянии aborted;
колбэки «после коммита» (`afterCommit` в Laravel, `postFlush`) должны
навешиваться на внешний коммит, иначе события уйдут для данных, которых в базе
ещё (или уже) нет.

**K15. Внешние вызовы в транзакции.** HTTP-запрос на 2-30 секунд означает
транзакцию на 2-30 секунд: удерживаются блокировки строк и xmin horizon
(`VACUUM` не чистит), соединение занято, растёт риск deadlock и таймаутов; при
падении внешнего сервиса транзакция откатится, а деньги у провайдера уже
списаны — согласованности всё равно нет. Правильно: транзакция пишет запись
«надо отправить» (outbox / job), коммит, затем отдельный воркер делает внешний
вызов с идемпотентным ключом и retry; события в приложении публикуются после
коммита (`dispatchAfterCommit`, `afterCommit` в очередях).

**K16. Retry на 40001/40P01.** Обёртка вокруг транзакции: 3-5 попыток с
экспоненциальной задержкой и джиттером, повторяется **вся** транзакция
целиком (снимок устарел, повторять один запрос бессмысленно). Требования к коду
внутри: никаких сайд-эффектов вне БД (письма, HTTP, файлы), состояние читается
заново внутри транзакции, генерация id/ключей идемпотентна. В Laravel
`DB::transaction($callback, $attempts)` уже умеет повторять при deadlock;
для `SERIALIZABLE` retry обязателен по определению.

**K17. Границы транзакции.** Оптимально — вокруг одной бизнес-операции в
сервисном слое («создать заказ», «списать баланс»), а не вокруг всего HTTP
запроса. Транзакция на весь запрос захватывает валидацию, рендеринг, вызовы
внешних систем и логирование; она живёт дольше, блокирует строки дольше и
неявно превращает читающие запросы в участников одной длинной транзакции.
Отдельно: не открывать транзакцию до того, как собраны все данные, и не
выполнять внутри неё долгие вычисления.

**K18. Списание баланса.** Атомарный `UPDATE ... SET balance = balance - :amount
WHERE id = :id AND balance >= :amount` + проверка числа затронутых строк —
самый простой и быстрый вариант, подходит, когда логика выражается одним
выражением. `SELECT ... FOR UPDATE` нужен, когда между чтением и записью есть
логика (проверка лимитов, расчёт бонусов, запись в журнал) — тогда все шаги
идут в одной транзакции. Версионная (оптимистичная) блокировка хороша для
форм редактирования, где конфликты редки и уместно сказать «данные изменились,
обновите страницу». В веб-приложении для денег обычно: транзакция + `FOR UPDATE`
в детерминированном порядке + журнал операций (см. F7).

**K19. Очередь на PostgreSQL.** Ядро — `SELECT ... FOR UPDATE SKIP LOCKED
LIMIT n` с последующей пометкой статуса (лучше одним запросом через CTE, см.
G3). Без `SKIP LOCKED` воркеры выстраиваются в очередь на одну строку и
параллелизм исчезает; с `NOWAIT` — падают с ошибкой. Застрявшие задачи
(воркер умер) возвращают по `locked_at < now() - interval '...'` — «reserved»
таймаут; повторные попытки считают в `attempts`, после N — в dead letter.
Нужен индекс под выборку (`(status, priority, id)` или частичный
`WHERE status = 'pending'`) и регулярная чистка/партиционирование, иначе таблица
раздувается мёртвыми строками.

**K20. Один запуск крона.** `pg_try_advisory_lock`/`pg_try_advisory_xact_lock` —
лок живёт в БД: при падении процесса соединение закрывается и лок снимается
автоматически (для транзакционного — на `COMMIT/ROLLBACK`). Redis-лок
(`SET NX PX`) не зависит от БД и быстрее, но требует TTL: при падении процесса
лок держится до истечения TTL, а при слишком коротком TTL возможен двойной
запуск (нужен продлевающий watchdog). Если и так работаешь с БД в задаче,
advisory lock проще и надёжнее; в pgbouncer — обязательно транзакционный
вариант.

**K21. Идемпотентность вебхуков.** Таблица обработанных событий с уникальным
ключом провайдера (`event_id`) и `INSERT ... ON CONFLICT DO NOTHING`: если
вставка не дала строки — событие уже обработано, выходим. Ключевое: вставка
маркера и бизнес-изменение должны быть в одной транзакции. Для платежей то же с
`idempotency_key` от клиента. Никогда не полагаться на «провайдер пришлёт
ровно один раз» — at-least-once доставка норма.

**K22. Оптимистичная блокировка в ORM.** Doctrine `@Version` (int или
timestamp) добавляет `WHERE version = :old` в `UPDATE` и бросает
`OptimisticLockException`, если затронуто 0 строк; в Eloquent это делают руками.
Пользователю показывают «запись изменена другим пользователем» — с диффом или
предложением перезагрузить форму; в API возвращают 409 Conflict. Плюс: нет
блокировок и ожиданий, дёшево; минус: работа пользователя может пропасть,
поэтому конфликты стоит по возможности сливать по полям.

### Миграции и деплой

**K23. Транзакционный DDL.** В PostgreSQL `CREATE TABLE`, `ALTER TABLE`,
`CREATE INDEX` и т.д. живут в транзакции: миграция из нескольких DDL либо
применяется целиком, либо не применяется вовсе — упавшая миграция не оставляет
схему «наполовину». Нельзя в транзакции: `CREATE INDEX CONCURRENTLY`,
`DROP INDEX CONCURRENTLY`, `REINDEX CONCURRENTLY`,
`ALTER TABLE ... DETACH PARTITION CONCURRENTLY`, `VACUUM`, `CREATE DATABASE`,
`ALTER TYPE ... ADD VALUE` (в старых версиях), `ALTER SYSTEM`. В инструментах
это отдельный флаг: `withinTransaction = false` (Laravel),
`isTransactional(): false` (Doctrine Migrations). И отдельно: перед DDL полезно
`SET lock_timeout` внутри той же транзакции (см. I8).

**K24. NOT NULL на 50 млн строк.** По шагам: 1) `ADD COLUMN` без дефолта или с
константным дефолтом — мгновенно; 2) деплой кода, который **пишет** новое поле
(и терпит `NULL` при чтении); 3) backfill батчами вне миграции; 4)
`CHECK (col IS NOT NULL) NOT VALID` → `VALIDATE CONSTRAINT` → `SET NOT NULL` →
`DROP CONSTRAINT` (см. I2); 5) деплой кода, который считает поле обязательным.
Каждый DDL-шаг — с `lock_timeout` и retry. Порядок принципиален: сначала схема,
совместимая с обеими версиями кода, потом код.

**K25. Переименование при постепенной раскатке.** Expand → migrate → contract
(см. I5): добавить новое имя, синхронизировать данные триггером, задеплоить код,
который пишет в оба и читает новое, дождаться полной раскатки, удалить старое
отдельным релизом. Мгновенный `RENAME` ломает поды со старым кодом — а во время
rolling deploy они работают всегда. Для таблиц то же плюс возможна
совместимая `VIEW` со старым именем.

**K26. Backfill.** В миграции — только для маленьких таблиц (сотни-тысячи
строк). Для больших: отдельная консольная команда или задача в очереди, батчами
по 1-10k с паузами, идемпотентно и с возможностью продолжить с места остановки
(см. I6). Причины: миграция должна быть быстрой и предсказуемой (её ждёт
деплой), долгая транзакция мешает `VACUUM` и репликации, а упавшую посередине
миграцию с миллионами `UPDATE` придётся откатывать целиком.

**K27. Миграция упала в проде.** В PostgreSQL сама схема останется
консистентной (транзакционный DDL) — но состояние трекера миграций и уже
выполненные *не*транзакционные шаги (`CONCURRENTLY`, backfill) нужно проверить
руками: невалидный индекс, частично залитые данные. Дальше: понять, упала по
таймауту блокировки (просто повторить в спокойный момент) или по данным
(исправлять данные/миграцию). `down()` спасает редко: он не вернёт удалённые
данные и часто сам не проверен, поэтому в проде опираются на «только
совместимые вперёд миграции» + бэкап/PITR, а не на откат. Практика: миграции
маленькие и по одной операции — тогда точка отказа понятна.

### Корректность и безопасность

**K28. Prepared statements.** Значения передаются отдельно от текста запроса,
поэтому не могут «дописать» SQL — экранирование не нужно в принципе. С
`PDO::ATTR_EMULATE_PREPARES = true` PDO подставляет значения сама (с
экранированием) — это менее строго и исторически было источником проблем при
кривых кодировках; для PostgreSQL обычно оставляют `false`, но при pgbouncer в
transaction pooling могут включать. Динамический `IN`: генерировать столько
плейсхолдеров, сколько значений (или передавать массив: `= ANY(:ids)` — в PG
удобнее и не «размножает» планы). `LIKE`: биндится **значение**, шаблон
собирается в PHP (`'%' . $q . '%'`), а спецсимволы `%`/`_` экранируются, если
пользователь не должен ими управлять. `ORDER BY` и имена
колонок/таблиц биндить нельзя — параметр это всегда значение, а не элемент
синтаксиса; поэтому направление и поле сортировки проверяют по белому списку.

**K29. Деньги.** `numeric`/`decimal` (или целые копейки `bigint`), никогда
`float`/`double`: двоичная плавающая точка не представляет 0.1 точно, суммы
«разъезжаются» на копейки. Из PostgreSQL `numeric` приезжает в PHP **строкой**
(`float` потерял бы точность) — сравнивать и складывать через bcmath/строковые
типы или конвертировать в целые копейки; в Doctrine это тип `decimal`, в
Eloquent — каст `decimal:2`. Итоги лучше считать в базе (`sum` по `numeric`
точен), а в PHP приводить к строке для вывода; округление задавать явно
(`round(x, 2)` в SQL) и одинаково во всех местах.

**K30. Даты и таймзоны.** В базе — `timestamptz` (хранится UTC, при чтении
приводится к `TimeZone` сессии); `timestamp` без зоны используют только когда
зона принципиально не важна («локальное время события»). В приложении держат UTC
и конвертируют в зону пользователя на выводе; серверный
`date_default_timezone_set('UTC')` + `TimeZone=UTC` на соединении избавляют от
сюрпризов. Грабли: сравнение `created_at::date = '2025-03-15'` зависит от зоны
сессии и ломает индекс (правильно — диапазон `>= ... AND < ...`, см. E6);
`BETWEEN '2025-01-01' AND '2025-12-31'` теряет последние сутки; хранение
локального времени без зоны + переход на летнее время даёт неоднозначные
метки.

**K31. UUID vs bigserial.** `bigserial` — 8 байт, монотонный: вставка идёт в
конец B-tree (хорошая локальность, меньше WAL и bloat), компактные FK и
индексы. Случайный UUIDv4 — 16 байт (в `uuid`-типе; как `text` — 36, так делать
не надо), вставки размазаны по всему индексу: больше грязных страниц, WAL и
раздувания, а все FK и составные индексы тяжелеют. Плюсы UUID: генерация на
клиенте (id известен до вставки — удобно для батчей и распределённых систем),
нет утечки количества сущностей, проще слияние баз. Компромисс — UUIDv7 (или
ULID): старшие биты — время, поэтому порядок вставки почти монотонный при
сохранении глобальной уникальности. В ORM ещё смотрят: `HasUuids` в Eloquent
меняет тип ключа во всех связях, поэтому решение принимается один раз на старте.

**K32. Soft delete.** ORM добавляет `deleted_at` и неявное условие
`WHERE deleted_at IS NULL` во все запросы модели. Последствия: индексы должны
учитывать это условие — частичный индекс `WHERE deleted_at IS NULL` меньше и
точнее, чем обычный; уникальность ломается («удалённый» email занимает
значение) — нужен частичный уникальный индекс
`CREATE UNIQUE INDEX ... ON customers (email) WHERE deleted_at IS NULL`; данные
накапливаются и таблица растёт (нужна архивация/партиционирование); легко
забыть условие в «сырых» запросах и отчётах, показав удалённые записи.

**K33. Переменная структура данных.** `jsonb` — когда набор полей заранее
неизвестен, читается целиком и не участвует в сложной аналитике: индексируется
GIN (`@>`, `?`) или B-tree по выражению (`(attributes->>'brand')`, см. E7).
Проблемы `jsonb`: нет типизации и ограничений, статистика по содержимому
слабая (планировщик плохо оценивает селективность), обновление большого
значения переписывает всю строку/TOAST, запросы становятся неочевидными. EAV
даёт гибкость, но join'ы и агрегаты по нему быстро становятся адом. Практика:
стабильные и фильтруемые атрибуты — отдельными колонками, «хвост» — в `jsonb`.

**K34. Потеря соединения с БД.** Не превращать в 500 всё подряд: отдавать 503 с
Retry-After на записи, отдавать кешированные данные на чтении, если продукт это
допускает; circuit breaker, чтобы не добивать базу ретраями; health-check,
разделяющий «приложение живо» и «БД доступна»; очереди с повторной попыткой для
отложенных операций. Важно логировать и алертить именно по типу ошибки
(connection refused / too many connections / timeout) — это разные инциденты.

**K35. «Тормозит ли база».** Сверху вниз: метрики приложения (время ответа
эндпоинта минус время в БД — видно, где потеря), затем `pg_stat_statements`
(топ по `total_exec_time`, сравнение до/после релиза), `log_min_duration_statement`
для конкретных медленных запросов, `auto_explain` для их планов,
`pg_stat_activity` в момент инцидента (что активно, кто кого блокирует через
`pg_blocking_pids`), `pg_stat_user_tables` (рост seq scan) и `pg_statio_*` (I/O).
Хороший ответ на собеседовании включает и обратную сторону: часто «база
тормозит» оказывается N+1, отсутствием кеша, hydration или нехваткой воркеров.

---

## Приложение. MySQL/InnoDB глазами постгресиста

Только для кругозора: отвечать можно про PostgreSQL, но уместно упомянутое
«а в MySQL это работает иначе» заметно поднимает уровень ответа. Ниже — четыре
отличия, которые действительно спрашивают, и короткий список остального.

### 1. Кластерный индекс вместо heap

В PostgreSQL таблица — это heap (неупорядоченная куча строк), а индексы
ссылаются на физическое расположение (`ctid`). В InnoDB таблица **и есть**
первичный индекс: данные лежат в листьях B-tree по PK. Отсюда:

- вторичный индекс хранит не «адрес строки», а значение PK, поэтому поиск по
  нему — это два спуска по дереву (secondary → PK). Длинный или случайный PK
  (UUIDv4, составной из строк) утяжеляет **все** вторичные индексы;
- выборка диапазона по PK — последовательное чтение (данные физически рядом),
  чего в PostgreSQL без `CLUSTER` не будет;
- нет PK — InnoDB втихую возьмёт первый `UNIQUE NOT NULL` или создаст скрытый
  6-байтный `row_id`; поэтому «таблица без PK» в MySQL — почти всегда ошибка.

Вывод для собеседования: «в MySQL выбор PK важнее, потому что PK физически
определяет порядок данных и входит в каждый вторичный индекс».

### 2. MVCC через undo log — и почему там нет VACUUM

PostgreSQL при `UPDATE` создаёт **новую версию строки** в той же таблице,
старая остаётся мусором, который убирает `VACUUM` (отсюда bloat, `n_dead_tup`,
autovacuum, wraparound). InnoDB обновляет строку **на месте**, а предыдущие
версии складывает в undo log; чистит их фоновый purge-поток.

Практическая разница:

- в MySQL нет `VACUUM` и раздувания таблиц от обновлений, зато долгая
  транзакция раздувает undo (метрика `History list length`) и замедляет чтение
  старых версий — то есть болезнь та же, симптом другой;
- «долгая открытая транзакция — зло» верно для обеих СУБД, но по разным
  причинам: в PostgreSQL она держит xmin horizon и запрещает чистку мёртвых
  строк, в InnoDB — удерживает undo-историю;
- `count(*)` без условий: в InnoDB тоже полный проход (хотя обычно по самому
  узкому индексу), а не готовый счётчик — это про InnoDB, старый MyISAM хранил
  точное число.

### 3. REPEATABLE READ по умолчанию — и это не то же самое

Уровень по умолчанию в MySQL — `REPEATABLE READ`, в PostgreSQL —
`READ COMMITTED`. Одинаковое название скрывает разное поведение:

| | PostgreSQL RR | MySQL/InnoDB RR |
|---|---|---|
| Фантомы | нет (снимок на транзакцию) | нет, но за счёт gap/next-key блокировок |
| Конфликт двух `UPDATE` | ошибка `40001`, нужен retry | одна транзакция **ждёт** другую (или `1205 lock wait timeout` / `1213 deadlock`) |
| Обычный `SELECT` | снимок транзакции | снимок транзакции (consistent read) |
| `SELECT ... FOR UPDATE`, `UPDATE`, `DELETE` | тот же снимок | **current read**: видят последнюю зафиксированную версию, а не свой снимок |

Последний пункт — самая коварная деталь InnoDB: в одной транзакции обычный
`SELECT` может не видеть строку, а `UPDATE`/`SELECT FOR UPDATE` её увидит и
изменит. Отсюда фраза, которая хорошо звучит на собеседовании: «в PostgreSQL
конфликтующие транзакции получают ошибку сериализации и повторяются, а в MySQL
они выстраиваются в очередь на блокировках — поэтому retry-логика нужна в обоих
случаях, но по разным кодам ошибок».

И про `SERIALIZABLE`: в PostgreSQL это оптимистичный SSI (отслеживание
rw-зависимостей, ошибка на коммите), в MySQL — пессимистичный подход, где все
`SELECT` неявно становятся `SELECT ... LOCK IN SHARE MODE`.

### 4. Gap-локи и next-key локи

В PostgreSQL блокировка строки живёт в заголовке версии строки (`xmax`), а
«блокировок диапазона» нет вовсе — предикатные блокировки появляются только на
`SERIALIZABLE`. InnoDB на `REPEATABLE READ` блокирует не только найденные
записи, но и **промежутки** между ними в индексе:

- **record lock** — блокировка индексной записи;
- **gap lock** — блокировка промежутка: в него нельзя вставить новую строку;
- **next-key lock** = record + gap перед ней — режим по умолчанию, именно он
  предотвращает фантомы;
- **insert intention lock** — ожидание вставки в заблокированный промежуток.

Следствия, которые обсуждают на собеседованиях:

- deadlock'и возникают между транзакциями, которые «не пересекаются по
  строкам»: они конкурируют за один промежуток индекса (классика — параллельные
  вставки соседних значений после `SELECT ... FOR UPDATE` по диапазону);
- `UPDATE`/`DELETE` **без подходящего индекса** блокирует все просканированные
  записи, то есть фактически всю таблицу — в PostgreSQL такой запрос тоже
  прочитает всю таблицу, но заблокирует только реально изменённые строки;
- на `READ COMMITTED` gap-локи в MySQL почти не используются — поэтому многие
  проекты (и, например, Rails/Django-мир) сознательно переключают уровень на RC,
  чтобы уменьшить количество deadlock'ов;
- проверки внешних ключей в InnoDB берут разделяемые блокировки на родительские
  строки — популярный источник неожиданных ожиданий; в PostgreSQL для этого есть
  более слабый `FOR KEY SHARE`.

Ещё одна практическая деталь: у InnoDB есть
`innodb_lock_wait_timeout` (по умолчанию 50 секунд), а PostgreSQL ждёт
блокировку **бесконечно**, пока не задан `lock_timeout` — поэтому в PostgreSQL
его обязательно выставляют перед миграциями (см. I8).

### 5. Неявная фиксация DDL

В PostgreSQL DDL транзакционный: миграцию из десяти `ALTER TABLE` можно
откатить целиком. В MySQL любой DDL вызывает **неявный commit** до и после
себя: открытая транзакция молча завершается, откатить `ALTER TABLE` нельзя.
MySQL 8.0 добавил *atomic DDL* — но это атомарность одного оператора (схема не
останется «наполовину изменённой»), а не транзакция вокруг нескольких.

Что из этого следует для миграций:

- одна миграция = один DDL-оператор, идемпотентно и с планом ручного ремонта:
  упавшая на середине миграция из пяти операторов оставит применёнными первые
  три;
- аналог `CREATE INDEX CONCURRENTLY` — это `ALGORITHM=INPLACE, LOCK=NONE`
  (online DDL); `ALGORITHM=INSTANT` (8.0.12+) добавляет колонку за миллисекунды,
  как `ADD COLUMN` с константным дефолтом в PostgreSQL 11+;
- там, где online DDL недоступен (смена типа, некоторые перестроения), берут
  внешние инструменты `gh-ost` или `pt-online-schema-change`: они создают
  теневую таблицу, догоняют её триггерами/binlog'ом и делают атомарное
  переименование — ровно та схема, которую в PostgreSQL мы описали в I4/H5,
  только автоматизированная.

### 6. Остальное коротко

- **Индексы**: в MySQL нет частичных индексов (`WHERE ...`) и до 8.0.13 не было
  функциональных; нет `INCLUDE`, нет GIN/GiST/BRIN, нет `CREATE INDEX
  CONCURRENTLY` (вместо него online DDL). Покрывающие индексы работают за счёт
  того, что PK и так лежит в каждом вторичном индексе.
- **Планировщик**: hash join только с 8.0.18, параллельного выполнения запросов
  практически нет, `EXPLAIN ANALYZE` появился в 8.0.18 и не показывает
  `Buffers`. Диагностика идёт через `performance_schema`/`sys`,
  `slow_query_log` и `pt-query-digest` вместо `pg_stat_statements`.
- **SQL-возможности**: CTE, рекурсивные CTE и оконные функции — только с MySQL
  8.0; `RETURNING` нет (есть в MariaDB); upsert — это
  `INSERT ... ON DUPLICATE KEY UPDATE` вместо `ON CONFLICT`; `SKIP LOCKED` и
  `NOWAIT` появились в 8.0 (то есть очередь на `SKIP LOCKED` там тоже возможна);
  нет массивов, нет `jsonb` c GIN (для массивов в JSON — multi-valued indexes
  с 8.0.17); нет `ILIKE`, потому что сравнение по умолчанию
  регистронезависимое (коллация `utf8mb4_0900_ai_ci`).
- **Репликация**: binlog (row-based по умолчанию) и GTID вместо WAL и
  physical/logical replication.
- **Автоинкремент**: `AUTO_INCREMENT` может оставлять дыры в значениях
  (откаты, `innodb_autoinc_lock_mode=2`) — как и `sequence` в PostgreSQL,
  которая не откатывается вместе с транзакцией.

Если на собеседовании спросят «а с MySQL работали?», честный и сильный ответ
звучит примерно так: «Работал в основном с PostgreSQL. Ключевые отличия понимаю:
в InnoDB кластерный PK и undo-based MVCC, изоляция по умолчанию
`REPEATABLE READ` с gap-локами, DDL нефункционален в транзакции — поэтому
миграции пишутся по одному оператору и с online DDL или gh-ost».
