-- The database user the orders-write function signs in as (Phase 8.1, ADR-0015): IAM token only, like the other
-- functions' users. It does what usp_CreatePurchaseOrder and usp_SetPurchaseOrderStatus did, and nothing more:
--   * reads suppliers (is it active?), orders and lines (the response, and the row a decision locks);
--   * inserts orders, their lines and audit rows, taking the order's id from its sequence first (behaviour 13);
--   * changes only an order's decision and its concurrency token (behaviour 11). No deletes.
create role orders_write login;

grant rds_iam to orders_write;

grant usage on schema purchasedesk to orders_write;

grant select on purchasedesk.purchase_orders, purchasedesk.purchase_order_lines, purchasedesk.suppliers to orders_write;

grant insert on purchasedesk.purchase_orders, purchasedesk.purchase_order_lines, purchasedesk.audit_log to orders_write;

grant update (status, decided_by, decided_at, row_version) on purchasedesk.purchase_orders to orders_write;

-- nextval on the orders' identity sequence. Inserts that take an identity default need no grant on its sequence.
grant usage on sequence purchasedesk.purchase_orders_id_seq to orders_write;
