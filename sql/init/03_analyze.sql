-- =============================================================================
-- SQL LAB: сбор статистики. Без свежей статистики EXPLAIN будет врать.
-- =============================================================================

\set ON_ERROR_STOP on
\timing on
\echo '=== [3/3] vacuum analyze ==='

VACUUM (ANALYZE);

SELECT relname AS table_name,
       to_char(n_live_tup, 'FM999,999,999') AS rows,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables
WHERE n_live_tup > 0
ORDER BY n_live_tup DESC;

\echo '=== SQL LAB готов. Задачи: TASKS.md ==='
