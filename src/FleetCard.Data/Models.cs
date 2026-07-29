namespace FleetCard.Data;

/// The outcome of an authorization request.
public sealed record AuthDecision(
    decimal AuthId,
    string Decision,
    decimal ApprovedAmount,
    string? Reason);

/// One declined swipe, as the exception report returns it.
public sealed record DeclinedAuthRow(
    decimal AuthId,
    DateTime RequestedAt,
    decimal Amount,
    string? DeclineReason,
    string MerchantName,
    string Mcc,
    string PanLast4);

/// What a settlement sweep claimed.
public sealed record SweepResult(decimal Swept, decimal Gross);

/// What pricing the batch cost.
public sealed record InterchangeResult(decimal Priced, decimal Interchange);

/// How a batch closed.
public sealed record BatchClose(decimal NetTotal, string Status);

/// One settlement batch on a business date.
public sealed record BatchSummaryRow(
    decimal BatchId,
    DateTime BusinessDate,
    string Status,
    decimal TxnCount,
    decimal GrossTotal,
    decimal InterchangeTot,
    decimal NetTotal,
    DateTime? ClosedAt);

/// A transaction that never made it into a batch.
public sealed record UnsettledRow(
    decimal TxnId,
    DateTime PostedAt,
    decimal GrossAmount,
    string Currency,
    string Status,
    string MerchantName,
    string PanLast4);

/// A booked rebate accrual.
public sealed record RebateAccrual(decimal Volume, decimal Amount, decimal? AccrualId);

/// A generated invoice.
public sealed record GeneratedInvoice(decimal InvoiceId, decimal AmountDue);

/// Spend for one vehicle over a period.
public sealed record VehicleSpendRow(
    decimal VehicleId,
    string? Plate,
    string FuelType,
    decimal FillCount,
    decimal Gallons,
    decimal Spend);

/// One line of a customer's rebate statement.
public sealed record RebateStatementRow(
    decimal AccrualId,
    DateTime PeriodStart,
    DateTime PeriodEnd,
    decimal Volume,
    decimal Amount,
    string Status);
