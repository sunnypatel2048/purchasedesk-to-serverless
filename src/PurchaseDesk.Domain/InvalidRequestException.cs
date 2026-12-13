namespace PurchaseDesk.Domain;

/// <summary>
/// A request the business rules refuse: the legacy procedures' THROW 50001, which the legacy API returns as
/// 400 with the message as <c>{"Message": "..."}</c> (behaviour 14 in docs/sqlserver-to-postgresql.md).
/// The message text is part of the contract: clients and the golden files see it.
/// </summary>
public sealed class InvalidRequestException(string message) : Exception(message);
