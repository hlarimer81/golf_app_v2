-- =============================================================================================
-- MERGE DUPLICATE COURSES (issue #98)
--
-- 'Buena Vista University Golf Course At Lake Creek Country Club' is in golf_courses four times,
-- so the course picker lists it four times. The request-course edge function inserted a new row
-- on every request, even for a course already imported. The function now returns the existing
-- course instead; this file cleans up the copies already made.
--
-- WHAT IT DOES, for every group of golf_courses rows with the same name AND location:
--   1. Keeps one row: the one most matches point at, then the one with most tees, then one with
--      greens, then the oldest.
--   2. Copies greens onto the keeper if it has none and a copy does.
--   3. Moves onto the keeper any tee it lacks (by tee_name) from a copy.
--   4. STOPS (rolls back everything) if a copy's tee has the same name as a keeper tee but a
--      different par, stroke index, rating or slope. Re-pointing a match at a tee with different
--      rating/slope would change what it banks for handicap, so a person must decide that one.
--   5. Re-points matches, course_requests and course_issues from the copies to the keeper, and
--      tee references to the keeper's tee of the same name.
--   6. Deletes the copies (their remaining tees go with them, ON DELETE CASCADE).
--
-- Nothing in round_differential refers to a course or tee by id (it stores course_name as text,
-- and the name is identical), so no banked round changes. There is no trigger on matches.
--
-- Step 1 below is read-only. Run it first and look at the result before running the rest.
--
-- SAFE TO RE-RUN: with no duplicates left it changes nothing.
-- =============================================================================================


-- ---------------------------------------------------------------------------------------------
-- 1. LOOK FIRST (read-only). Every duplicate group, with what points at each row.
-- ---------------------------------------------------------------------------------------------
SELECT c.name, c.location, c.id, c.created_at,
       (c.greens IS NOT NULL)                                          AS has_greens,
       (SELECT count(*) FROM tee_boxes t WHERE t.course_id = c.id)     AS tees,
       (SELECT string_agg(t.tee_name || ' ' || coalesce(t.rating::text, '?') || '/' ||
                          coalesce(t.slope::text, '?'), ', ' ORDER BY t.tee_name)
          FROM tee_boxes t WHERE t.course_id = c.id)                   AS tee_rating_slope,
       (SELECT count(*) FROM matches m WHERE m.course_id = c.id)       AS matches
  FROM golf_courses c
 WHERE EXISTS (SELECT 1 FROM golf_courses d
                WHERE d.id <> c.id AND d.name = c.name
                  AND d.location IS NOT DISTINCT FROM c.location)
 ORDER BY c.name, c.created_at;


-- ---------------------------------------------------------------------------------------------
-- 2. THE MERGE.
-- ---------------------------------------------------------------------------------------------
-- One DO block: a single statement, so it is all-or-nothing however the SQL editor sends it.
-- (The first version was a BEGIN ... COMMIT script around a temp table. The Supabase editor does
-- not hold a transaction open across statements, so the table was gone before it was used.)
DO $merge$
DECLARE
  bad text;
  n   int;
BEGIN

DROP TABLE IF EXISTS course_merge;
CREATE TEMP TABLE course_merge AS
WITH ranked AS (
  SELECT c.id, c.name, c.location,
         row_number() OVER (
           PARTITION BY c.name, coalesce(c.location, '')
           ORDER BY (SELECT count(*) FROM matches m WHERE m.course_id = c.id) DESC,
                    (SELECT count(*) FROM tee_boxes t WHERE t.course_id = c.id) DESC,
                    (c.greens IS NOT NULL) DESC,
                    c.created_at, c.id
         ) AS rn
    FROM golf_courses c
)
SELECT d.id AS dup_id, k.id AS keep_id
  FROM ranked d
  JOIN ranked k ON k.name = d.name
               AND k.location IS NOT DISTINCT FROM d.location
               AND k.rn = 1
 WHERE d.rn > 1;

-- Greens: fill the keeper's from a copy if it has none.
UPDATE golf_courses k
   SET greens = (SELECT g.greens FROM course_merge cm JOIN golf_courses g ON g.id = cm.dup_id
                  WHERE cm.keep_id = k.id AND g.greens IS NOT NULL
                  ORDER BY g.created_at LIMIT 1),
       updated_at = now()
 WHERE k.greens IS NULL
   AND k.id IN (SELECT keep_id FROM course_merge)
   AND EXISTS (SELECT 1 FROM course_merge cm JOIN golf_courses g ON g.id = cm.dup_id
                WHERE cm.keep_id = k.id AND g.greens IS NOT NULL);

-- Tees the keeper lacks: move one copy of each tee_name across.
UPDATE tee_boxes t
   SET course_id = mv.keep_id, updated_at = now()
  FROM (
    SELECT DISTINCT ON (cm.keep_id, t2.tee_name) t2.id, cm.keep_id
      FROM course_merge cm
      JOIN tee_boxes t2 ON t2.course_id = cm.dup_id
     WHERE NOT EXISTS (SELECT 1 FROM tee_boxes kt
                        WHERE kt.course_id = cm.keep_id AND kt.tee_name = t2.tee_name)
     ORDER BY cm.keep_id, t2.tee_name, t2.created_at, t2.id
  ) mv
 WHERE t.id = mv.id;

-- Every tee left on a copy now has a same-named tee on the keeper. They must agree.
  SELECT string_agg(DISTINCT g.name || ' / ' || dt.tee_name, '; ') INTO bad
    FROM course_merge cm
    JOIN golf_courses g ON g.id = cm.dup_id
    JOIN tee_boxes dt ON dt.course_id = cm.dup_id
    JOIN tee_boxes kt ON kt.course_id = cm.keep_id AND kt.tee_name = dt.tee_name
   WHERE dt.par          IS DISTINCT FROM kt.par
      OR dt.stroke_index IS DISTINCT FROM kt.stroke_index
      OR dt.rating       IS DISTINCT FROM kt.rating
      OR dt.slope        IS DISTINCT FROM kt.slope;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'Copies disagree on tee data, nothing changed. Decide which is right: %', bad;
  END IF;

-- Tee references: copy's tee -> keeper's tee of the same name.
UPDATE matches m
   SET tee_box_id = kt.id
  FROM course_merge cm
  JOIN tee_boxes dt ON dt.course_id = cm.dup_id
  JOIN tee_boxes kt ON kt.course_id = cm.keep_id AND kt.tee_name = dt.tee_name
 WHERE m.tee_box_id = dt.id;

UPDATE course_issues ci
   SET tee_box_id = kt.id
  FROM course_merge cm
  JOIN tee_boxes dt ON dt.course_id = cm.dup_id
  JOIN tee_boxes kt ON kt.course_id = cm.keep_id AND kt.tee_name = dt.tee_name
 WHERE ci.tee_box_id = dt.id;

-- Course references.
UPDATE matches m        SET course_id = cm.keep_id
  FROM course_merge cm WHERE m.course_id = cm.dup_id;
UPDATE course_requests r SET created_course_id = cm.keep_id
  FROM course_merge cm WHERE r.created_course_id = cm.dup_id;
UPDATE course_issues ci SET course_id = cm.keep_id
  FROM course_merge cm WHERE ci.course_id = cm.dup_id;

-- Nothing may still point at a copy, or the delete would null it out or cascade it away.
  SELECT count(*) INTO n FROM matches m
   WHERE m.course_id IN (SELECT dup_id FROM course_merge)
      OR m.tee_box_id IN (SELECT t.id FROM tee_boxes t
                           WHERE t.course_id IN (SELECT dup_id FROM course_merge));
  IF n > 0 THEN
    RAISE EXCEPTION '% matches still point at a duplicate course or its tees, nothing changed', n;
  END IF;

DELETE FROM golf_courses WHERE id IN (SELECT dup_id FROM course_merge);

RAISE NOTICE 'Merged away % duplicate course rows', (SELECT count(*) FROM course_merge);
DROP TABLE course_merge;

END $merge$;


-- ---------------------------------------------------------------------------------------------
-- 3. VERIFY.
-- ---------------------------------------------------------------------------------------------
-- Expect no rows: no course name + location is listed twice.
SELECT name, location, count(*)
  FROM golf_courses
 GROUP BY name, location
HAVING count(*) > 1;

-- Expect one row, with its tees and the matches that were played on any copy.
SELECT c.id, c.name, c.location, (c.greens IS NOT NULL) AS has_greens,
       (SELECT count(*) FROM tee_boxes t WHERE t.course_id = c.id) AS tees,
       (SELECT count(*) FROM matches m WHERE m.course_id = c.id)   AS matches
  FROM golf_courses c
 WHERE c.name = 'Buena Vista University Golf Course At Lake Creek Country Club';
