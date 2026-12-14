-- Stop, restore or report the legacy app's writes to SQL Server (the write cutover, Phase 8).
--
--   sqlcmd variables: Action = freeze | thaw | state, AppLogin = the app's database user
--   (IIS APPPOOL\PurchaseDesk on the legacy server; make verify-test uses a stand-in).
--
-- The app's user may only EXECUTE procedures (the boot script grants it on the schema), and two of them write:
-- usp_CreatePurchaseOrder and usp_SetPurchaseOrderStatus. freeze denies EXECUTE on those two, so every write the
-- app attempts fails while its reads go on. thaw revokes the deny, which leaves the schema-wide grant in force.
-- Nothing else changes: the database stays read-write, so DMS keeps replicating (it writes its own safeguard
-- table) and the lag probe can still insert heartbeats. A DENY applies from the next statement on.
--
-- Prints one line: legacy-writes|frozen, legacy-writes|open, or legacy-writes|partial (one of the two denied).
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @action nvarchar(10) = N'$(Action)', @user sysname = N'$(AppLogin)';

IF USER_ID(@user) IS NULL
    THROW 50000, N'The app''s database user does not exist.', 1;

DECLARE @to nvarchar(260) = QUOTENAME(@user), @sql nvarchar(max);
IF @action = N'freeze'
    SET @sql = N'DENY EXECUTE ON dbo.usp_CreatePurchaseOrder TO ' + @to + N';
                 DENY EXECUTE ON dbo.usp_SetPurchaseOrderStatus TO ' + @to + N';';
ELSE IF @action = N'thaw'
    SET @sql = N'REVOKE EXECUTE ON dbo.usp_CreatePurchaseOrder FROM ' + @to + N';
                 REVOKE EXECUTE ON dbo.usp_SetPurchaseOrderStatus FROM ' + @to + N';';
ELSE IF @action <> N'state'
    THROW 50000, N'Action is freeze, thaw or state.', 1;
IF @sql IS NOT NULL
    EXEC sys.sp_executesql @sql;

SELECT CONCAT(N'legacy-writes|', CASE COUNT(*) WHEN 2 THEN N'frozen' WHEN 0 THEN N'open' ELSE N'partial' END)
FROM sys.database_permissions
WHERE class = 1 AND state = 'D' AND permission_name = 'EXECUTE' AND grantee_principal_id = USER_ID(@user)
  AND major_id IN (OBJECT_ID(N'dbo.usp_CreatePurchaseOrder'), OBJECT_ID(N'dbo.usp_SetPurchaseOrderStatus'));
