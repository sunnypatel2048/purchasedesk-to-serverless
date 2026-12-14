using Npgsql;
using PurchaseDesk.Domain;
using PurchaseDesk.Hosting;

namespace PurchaseDesk.Tests;

/// <summary>
/// The statuses legacy's SqlErrorExceptionFilter gave the procedures' THROW numbers (behaviour 14), with the rule's
/// own message. Anything else stays an unexpected error: the middleware's 500.
/// </summary>
public class RuleStatusTests
{
    [Fact]
    public void Each_rule_keeps_its_legacy_status_and_message()
    {
        Assert.Equal((400, "bad"), ReadApi.RuleStatus(new InvalidRequestException("bad")));
        Assert.Equal((404, "gone"), ReadApi.RuleStatus(new NotFoundException("gone")));
        Assert.Equal((409, "stale"), ReadApi.RuleStatus(new ConflictException("stale")));
        Assert.Equal((422, "over"), ReadApi.RuleStatus(new ApprovalLimitException("over")));
    }

    [Fact]
    public void A_reused_idempotency_key_is_a_422()
    {
        Assert.Equal((422, "reused"), ReadApi.RuleStatus(new KeyReusedException("reused")));
    }

    [Fact]
    public void A_value_longer_than_its_column_is_a_400_with_legacys_message()
    {
        var tooLong = new PostgresException("value too long for type character varying(40)", "ERROR", "ERROR",
            PostgresErrorCodes.StringDataRightTruncation);
        Assert.Equal((400, "A value is longer than the field allows."), ReadApi.RuleStatus(tooLong));
    }

    [Fact]
    public void Anything_else_is_unexpected()
    {
        Assert.Null(ReadApi.RuleStatus(new InvalidOperationException("boom")));
        Assert.Null(ReadApi.RuleStatus(new PostgresException("deadlock", "ERROR", "ERROR", PostgresErrorCodes.DeadlockDetected)));
    }
}
