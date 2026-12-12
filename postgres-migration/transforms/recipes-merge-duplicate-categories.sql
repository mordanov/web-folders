\set ON_ERROR_STOP on

BEGIN;

LOCK TABLE recipe_categories IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE recipe_categories_association IN SHARE ROW EXCLUSIVE MODE;

DO
$$
DECLARE
  category_count integer;
  older_bytes bytea;
  newer_bytes bytea;
  overlapping_links integer;
BEGIN
  SELECT count(*) INTO category_count
  FROM recipe_categories
  WHERE id IN (13, 27);
  IF category_count <> 2 THEN
    RAISE EXCEPTION
      'expected duplicate recipe category ids 13 and 27, found %',
      category_count;
  END IF;

  SELECT convert_to(name, 'UTF8') INTO older_bytes
  FROM recipe_categories
  WHERE id = 13;
  SELECT convert_to(name, 'UTF8') INTO newer_bytes
  FROM recipe_categories
  WHERE id = 27;
  IF older_bytes <> newer_bytes THEN
    RAISE EXCEPTION 'recipe category ids 13 and 27 are no longer identical';
  END IF;

  SELECT count(*) INTO overlapping_links
  FROM recipe_categories_association AS older
  JOIN recipe_categories_association AS newer
    ON newer.recipe_id = older.recipe_id
  WHERE older.category_id = 13
    AND newer.category_id = 27;
  IF overlapping_links <> 0 THEN
    RAISE EXCEPTION
      'cannot merge duplicate categories with % overlapping recipe links',
      overlapping_links;
  END IF;
END
$$;

UPDATE recipe_categories_association
SET category_id = 13
WHERE category_id = 27;

DELETE FROM recipe_categories
WHERE id = 27;

COMMIT;
