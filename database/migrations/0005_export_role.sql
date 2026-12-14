-- The database user the export function signs in as (Phase 7.4, ADR-0015): IAM token only, like the read functions'
-- users (migration 0004), and able to read only the three tables the export joins.
create role export_read login;

grant rds_iam to export_read;

grant usage on schema purchasedesk to export_read;

grant select on purchasedesk.purchase_orders, purchasedesk.purchase_order_lines, purchasedesk.suppliers to export_read;
