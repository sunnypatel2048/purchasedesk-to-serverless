-- The database users the read functions sign in as (Phase 6.3, ADR-0015): one per function, each able to read only
-- the tables its queries use. They have no password: rds_iam makes Aurora accept only a 15-minute IAM token, which
-- each function's IAM role may request for its own user alone (rds-db:connect). Locally, make db-test and make dev-db
-- create rds_iam first, since only RDS predefines it.
create role suppliers_read login;

grant rds_iam to suppliers_read;

grant usage on schema purchasedesk to suppliers_read;

grant select on purchasedesk.suppliers to suppliers_read;

-- Orders read their supplier's name too.
create role orders_read login;

grant rds_iam to orders_read;

grant usage on schema purchasedesk to orders_read;

grant select on purchasedesk.purchase_orders, purchasedesk.purchase_order_lines, purchasedesk.suppliers to orders_read;
