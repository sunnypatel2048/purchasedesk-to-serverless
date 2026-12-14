-- Advance every identity sequence in the purchasedesk schema past the highest id its table holds (behaviour 10).
-- DMS copies SQL Server's IDENTITY values but leaves PostgreSQL's sequences where they were, so without this the
-- first order created after the write cutover collides with a copied one. make cutover runs it through the Data API
-- once DMS has stopped; make db-test runs it in Docker.
--
-- One statement, so the Data API can run it, and one row per table: table|highest id|value set. The next id is the
-- highest plus one; an empty table starts at 1. Safe to run twice.
with identity_columns as (
    select table_name, column_name,
           pg_get_serial_sequence(format('%I.%I', table_schema, table_name), column_name) as sequence_name,
           format('select max(%I) as m from %I.%I', column_name, table_schema, table_name) as highest_query
    from information_schema.columns
    where table_schema = 'purchasedesk' and is_identity = 'YES'
),
highest as (
    select table_name, sequence_name,
           (xpath('/row/m/text()', query_to_xml(highest_query, false, true, '')))[1]::text::bigint as highest_id
    from identity_columns
)
select concat_ws('|', table_name, coalesce(highest_id::text, 'none'),
                 setval(sequence_name, coalesce(highest_id, 1), highest_id is not null)::text) as reset
from highest
order by table_name;
