-- The role AWS DMS writes the legacy data with (Phase 5.3, ADR-0014). Least privilege: it can read and change the
-- rows of the four tables and keep DMS's own tables in awsdms_control, and nothing else: no superuser, no
-- ownership, no access to migrations.applied. It cannot log in until scripts/dms.sh gives it the password from
-- Parameter Store (make secrets), so no password is in the repo or in Terraform.
create role dms nologin;

grant usage on schema purchasedesk to dms;

grant select, insert, update, delete
    on purchasedesk.suppliers, purchasedesk.purchase_orders, purchasedesk.purchase_order_lines, purchasedesk.audit_log
    to dms;

-- DMS's control tables (apply exceptions, status, validation failures), set by ControlSchema in the task settings.
create schema awsdms_control;

grant usage, create on schema awsdms_control to dms;
