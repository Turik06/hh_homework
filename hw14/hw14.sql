BEGIN;
SET LOCAL TIME ZONE 'UTC';

-- Какую неделю берём и до какого времени есть данные.
CREATE TEMP TABLE params AS
SELECT timestamptz '2026-08-03 00:00+00' AS week_start,
       timestamptz '2026-08-10 00:00+00' AS week_end,
       timestamptz '2026-08-10 00:15+00' AS cutoff,
       interval '60 minutes' AS window_length;

-- Данные для примера.
CREATE TEMP TABLE events (
    event_id   integer NOT NULL,
    user_id    text NOT NULL,
    attempt_id text NOT NULL,
    event_time timestamptz NOT NULL,
    event_type text NOT NULL,
    movie_id   text
);

INSERT INTO events VALUES
    ( 1, 'U1', 'A1', '2026-08-03 09:00+00', 'search_start', NULL),
    ( 2, 'U2', 'A3', '2026-08-04 12:00+00', 'search_start', NULL),
    ( 3, 'U2', 'A3', '2026-08-04 12:03+00', 'movie_open', 'M2'),
    ( 4, 'U2', 'A3', '2026-08-04 12:05+00', 'play_start', 'M2'),
    ( 5, 'U2', 'A3', '2026-08-04 12:20+00', 'watch_10m', 'M2'),
    ( 6, 'U2', 'A3', '2026-08-04 12:35+00', 'watch_10m', 'M2'),
    ( 7, 'U3', 'A4', '2026-08-05 14:00+00', 'search_start', NULL),
    ( 8, 'U3', 'A4', '2026-08-05 14:05+00', 'movie_open', 'M3'),
    ( 9, 'U3', 'A4', '2026-08-05 14:10+00', 'play_start', 'M3'),
    (10, 'U3', 'A4', '2026-08-05 15:01+00', 'watch_10m', 'M3'),
    (11, 'U4', 'A5', '2026-08-06 18:00+00', 'search_start', NULL),
    (12, 'U4', 'A5', '2026-08-06 18:02+00', 'movie_open', 'M4'),
    (13, 'U1', 'A2', '2026-08-09 23:15+00', 'search_start', NULL),
    (14, 'U1', 'A2', '2026-08-09 23:20+00', 'movie_open', 'M1'),
    (15, 'U1', 'A2', '2026-08-09 23:25+00', 'play_start', 'M1'),
    (16, 'U5', 'A6', '2026-08-09 23:40+00', 'search_start', NULL),
    (17, 'U5', 'A6', '2026-08-09 23:42+00', 'movie_open', 'M5'),
    (18, 'U5', 'A6', '2026-08-09 23:45+00', 'play_start', 'M5'),
    (19, 'U5', 'A6', '2026-08-10 00:00+00', 'watch_10m', 'M5'),
    (20, 'U1', 'A2', '2026-08-10 00:15+00', 'watch_10m', 'M1');

SELECT *
FROM events
ORDER BY event_time, event_id;

-- Проверяем данные.
SELECT count(*) AS events,
       count(*) - count(DISTINCT event_id) AS duplicate_event_rows,
       count(*) FILTER (WHERE event_type = 'search_start') AS search_starts,
       count(DISTINCT user_id) AS users,
       count(*) FILTER (
           WHERE event_type <> 'search_start' AND movie_id IS NULL
       ) AS missing_movie
FROM events;

WITH checks_by_attempt AS (
    SELECT attempt_id,
           count(*) FILTER (WHERE event_type = 'search_start') AS starts,
           count(DISTINCT user_id) AS users
    FROM events
    GROUP BY attempt_id
)
SELECT count(*) AS attempts,
       count(*) FILTER (WHERE starts <> 1) AS invalid_start_count,
       round(100.0 * count(*) FILTER (WHERE starts <> 1)
             / nullif(count(*), 0), 2) AS invalid_start_pct,
       count(*) FILTER (WHERE users <> 1) AS invalid_user_count
FROM checks_by_attempt;

-- Берём поиски, начатые за неделю.
CREATE TEMP TABLE starts AS
SELECT e.attempt_id, e.user_id, e.event_time AS start_time,
       e.event_time + p.window_length AS window_end,
       e.event_time + p.window_length <= p.cutoff AS mature,
       least(e.event_time + p.window_length, p.cutoff) AS last_visible_time
FROM events e
CROSS JOIN params p
WHERE e.event_type = 'search_start'
  AND e.event_time >= p.week_start
  AND e.event_time < p.week_end
  AND e.event_time <= p.cutoff;

-- Ищем карточку, запуск и просмотр по порядку.
-- Оставляем и поиски без результата.
CREATE TEMP TABLE attempt_steps AS
SELECT s.attempt_id, s.user_id, s.start_time, s.window_end, s.mature,
       CASE
           WHEN count(w.event_id) > 0 THEN 3
           WHEN count(p.event_id) > 0 THEN 2
           WHEN count(o.event_id) > 0 THEN 1
           ELSE 0
       END AS last_step,
       min(w.event_time) AS first_success_time
FROM starts s
LEFT JOIN events o
    ON o.attempt_id = s.attempt_id AND o.user_id = s.user_id
   AND o.event_type = 'movie_open'
   AND o.event_time > s.start_time AND o.event_time <= s.last_visible_time
LEFT JOIN events p
    ON p.attempt_id = s.attempt_id AND p.user_id = s.user_id
   AND p.event_type = 'play_start' AND p.movie_id = o.movie_id
   AND p.event_time > o.event_time AND p.event_time <= s.last_visible_time
LEFT JOIN events w
    ON w.attempt_id = s.attempt_id AND w.user_id = s.user_id
   AND w.event_type = 'watch_10m' AND w.movie_id = p.movie_id
   AND w.event_time > p.event_time AND w.event_time <= s.last_visible_time
GROUP BY s.attempt_id, s.user_id, s.start_time, s.window_end, s.mature;

CREATE TEMP TABLE attempt_facts AS
SELECT attempt_id, user_id, start_time, window_end, mature,
       CASE WHEN mature THEN last_step END AS counted_step,
       first_success_time AS observed_success_time,
       CASE WHEN mature THEN (last_step = 3)::integer END AS success,
       CASE WHEN mature THEN
           extract(epoch FROM first_success_time - start_time) / 60
       END AS minutes_to_success
FROM attempt_steps;

SELECT attempt_id, user_id, start_time, window_end, mature, counted_step,
       observed_success_time, success, round(minutes_to_success, 2) AS minutes_to_success
FROM attempt_facts
ORDER BY attempt_id;

-- Берём самый дальний шаг для каждого аккаунта.
CREATE TEMP TABLE user_facts AS
SELECT user_id, max(counted_step) AS last_step
FROM attempt_facts
WHERE mature
GROUP BY user_id;

-- Считаем, сколько аккаунтов и попыток дошло до каждого шага.
WITH steps(step, label) AS (
    VALUES (0, 'Поиск'), (1, 'Карточка'), (2, 'Запуск'), (3, '10 минут просмотра')
), counts AS (
    SELECT s.step, s.label,
           (SELECT count(*) FROM user_facts u WHERE u.last_step >= s.step) AS users,
           (SELECT count(*) FROM attempt_facts a
            WHERE a.mature AND a.counted_step >= s.step) AS attempts
    FROM steps s
)
SELECT label, users,
       round(100.0 * users / nullif(lag(users) OVER (ORDER BY step), 0), 2) AS users_prev_pct,
       round(100.0 * users / nullif(max(users) OVER (), 0), 2) AS users_start_pct,
       attempts,
       round(100.0 * attempts / nullif(lag(attempts) OVER (ORDER BY step), 0), 2) AS attempts_prev_pct,
       round(100.0 * attempts / nullif(max(attempts) OVER (), 0), 2) AS attempts_start_pct
FROM counts
ORDER BY step;

-- Считаем долю успехов и время до просмотра.
SELECT count(*) AS mature_attempts,
       count(minutes_to_success) AS successful_attempts,
       round(100.0 * avg(success), 2) AS conversion_60m_pct,
       round((percentile_cont(0.5) WITHIN GROUP (
           ORDER BY minutes_to_success
       ))::numeric, 2) AS median_minutes
FROM attempt_facts
WHERE mature;

ROLLBACK;
