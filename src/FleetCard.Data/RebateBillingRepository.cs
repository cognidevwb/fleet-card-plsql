using System.Data;
using Dapper;

namespace FleetCard.Data;

/// <summary>
/// Rebates and invoicing.
///
/// Every method delegates to <c>PKG_REBATE_BILLING</c> (see
/// <c>sql/04_pkg_rebate_billing.sql</c>). The marginal tier walk that decides
/// what a customer earns, the FX fallback to the last fixing on or before the
/// date, and the double-apply guard on rebates are all in PL/SQL — untestable
/// from here, and the first thing anyone reimplementing this gets wrong.
/// </summary>
public sealed class RebateBillingRepository
{
    private readonly IDbConnection _db;

    public RebateBillingRepository(IDbConnection db) => _db = db;

    /// Backed by the pkg_rebate_billing.convert_amount FUNCTION.
    public async Task<decimal> ConvertAmountAsync(
        decimal amount, string fromCcy, string toCcy, DateTime onDate, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_amount", amount);
        p.Add("p_from_ccy", fromCcy);
        p.Add("p_to_ccy", toCcy);
        p.Add("p_on_date", onDate);
        p.Add("result", dbType: DbType.Decimal, direction: ParameterDirection.ReturnValue);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_rebate_billing.convert_amount", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("result");
    }

    /// Backed by the pkg_rebate_billing.tiered_rebate FUNCTION — the marginal
    /// tier walk.
    public async Task<decimal> TieredRebateAsync(
        decimal rebatePlanId, decimal volume, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_rebate_plan_id", rebatePlanId);
        p.Add("p_volume", volume);
        p.Add("result", dbType: DbType.Decimal, direction: ParameterDirection.ReturnValue);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_rebate_billing.tiered_rebate", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("result");
    }

    /// Backed by pkg_rebate_billing.accrue_rebate
    /// (IN p_customer_id, IN p_from, IN p_to, OUT p_volume, OUT p_amount, OUT p_accrual_id).
    public async Task<RebateAccrual> AccrueRebateAsync(
        decimal customerId, DateTime from, DateTime to, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_from", from);
        p.Add("p_to", to);
        p.Add("p_volume", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_amount", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_accrual_id", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_rebate_billing.accrue_rebate", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new RebateAccrual(
            p.Get<decimal>("p_volume"),
            p.Get<decimal>("p_amount"),
            p.Get<decimal?>("p_accrual_id"));
    }

    /// Backed by pkg_rebate_billing.generate_invoice
    /// (IN p_customer_id, IN p_from, IN p_to, OUT p_invoice_id, OUT p_amount_due).
    public async Task<GeneratedInvoice> GenerateInvoiceAsync(
        decimal customerId, DateTime from, DateTime to, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_from", from);
        p.Add("p_to", to);
        p.Add("p_invoice_id", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_amount_due", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_rebate_billing.generate_invoice", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new GeneratedInvoice(
            p.Get<decimal>("p_invoice_id"),
            p.Get<decimal>("p_amount_due"));
    }

    /// Backed by pkg_rebate_billing.apply_rebate_to_invoice
    /// (IN p_invoice_id, IN p_accrual_id, OUT p_new_due).
    public async Task<decimal> ApplyRebateToInvoiceAsync(
        decimal invoiceId, decimal accrualId, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_invoice_id", invoiceId);
        p.Add("p_accrual_id", accrualId);
        p.Add("p_new_due", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_rebate_billing.apply_rebate_to_invoice", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("p_new_due");
    }

    /// Backed by pkg_rebate_billing.spend_by_vehicle
    /// (IN p_customer_id, IN p_from, IN p_to, OUT p_cursor SYS_REFCURSOR).
    public async Task<IReadOnlyList<VehicleSpendRow>> SpendByVehicleAsync(
        decimal customerId, DateTime from, DateTime to, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_from", from);
        p.Add("p_to", to);
        p.Add("p_cursor", dbType: DbType.Object, direction: ParameterDirection.Output);

        var rows = await _db.QueryAsync<VehicleSpendRow>(new CommandDefinition(
            "pkg_rebate_billing.spend_by_vehicle", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return rows.AsList();
    }

    /// Backed by pkg_rebate_billing.rebate_statement
    /// (IN p_customer_id, OUT p_cursor SYS_REFCURSOR).
    public async Task<IReadOnlyList<RebateStatementRow>> RebateStatementAsync(
        decimal customerId, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_cursor", dbType: DbType.Object, direction: ParameterDirection.Output);

        var rows = await _db.QueryAsync<RebateStatementRow>(new CommandDefinition(
            "pkg_rebate_billing.rebate_statement", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return rows.AsList();
    }
}
