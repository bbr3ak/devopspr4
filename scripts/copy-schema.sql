-- pgloader created mattermost.* from the MySQL schema. The application owns public.*.
BEGIN;
TRUNCATE public.systems;

DO $copy$
DECLARE
    table_name text;
    target_columns text;
    source_columns text;
    source_count bigint;
    target_count bigint;
BEGIN
    FOR table_name IN
        SELECT tablename FROM pg_tables WHERE schemaname = 'mattermost' ORDER BY tablename
    LOOP
        IF to_regclass(format('public.%I', table_name)) IS NULL THEN
            RAISE EXCEPTION 'No Mattermost PostgreSQL table for %', table_name;
        END IF;

        SELECT string_agg(format('%I', target.attname), ', ' ORDER BY target.attnum),
               string_agg(
                   format('%I::text::%s', source.attname, format_type(target.atttypid, NULL)),
                   ', ' ORDER BY target.attnum
               )
        INTO target_columns, source_columns
        FROM pg_attribute AS target
        JOIN pg_attribute AS source USING (attname)
        WHERE target.attrelid = to_regclass(format('public.%I', table_name))
          AND source.attrelid = to_regclass(format('mattermost.%I', table_name))
          AND target.attnum > 0 AND NOT target.attisdropped AND target.attgenerated = ''
          AND source.attnum > 0 AND NOT source.attisdropped;

        IF target_columns IS NULL THEN
            RAISE EXCEPTION 'No shared columns for %', table_name;
        END IF;
        EXECUTE format('INSERT INTO public.%I (%s) SELECT %s FROM mattermost.%I',
                       table_name, target_columns, source_columns, table_name);
        GET DIAGNOSTICS target_count = ROW_COUNT;
        EXECUTE format('SELECT count(*) FROM mattermost.%I', table_name) INTO source_count;
        IF source_count <> target_count THEN
            RAISE EXCEPTION 'Row count mismatch for %', table_name;
        END IF;
    END LOOP;
END;
$copy$;

COMMIT;
