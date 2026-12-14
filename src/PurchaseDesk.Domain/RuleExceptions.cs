namespace PurchaseDesk.Domain;

// The write procedures' other THROW numbers (behaviour 14 in docs/sqlserver-to-postgresql.md). Like
// InvalidRequestException (50001), each carries the procedure's message, which clients and the golden files see.

/// <summary>THROW 50002: the order, or an active supplier, is not there. The legacy API answers 404.</summary>
public sealed class NotFoundException(string message) : Exception(message);

/// <summary>THROW 50003 and 50004: a stale Version, or an order no longer Pending. The legacy API answers 409.</summary>
public sealed class ConflictException(string message) : Exception(message);

/// <summary>THROW 50005: approving an order whose total is over the approval limit. The legacy API answers 422.</summary>
public sealed class ApprovalLimitException(string message) : Exception(message);

/// <summary>
/// An idempotency key sent again with a different request (Phase 8.2; legacy had no keys). Answered 422, as the IETF
/// Idempotency-Key draft asks, so a client sees it reused a key rather than a duplicate it did not mean.
/// </summary>
public sealed class KeyReusedException(string message) : Exception(message);
