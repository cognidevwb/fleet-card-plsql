using System.Data;
using Dapper;

namespace FleetCard.Data;

/// <summary>
/// The nightly settlement cycle.
///
/// Every method delegates to <c>PKG_SETTLEMENT</c> (see
/// <c>sql/03_pkg_settlement.sql</c>). The cursor-driven sweep, the interchange
/// rate resolution with its MCC-then-network fallback, the out-of-balance check
/// and the dynamic-SQL reprice path are all in PL/SQL.
/// </summary>
public sealed class SettlementRepository
{
    private readonly IDbConnection _db;

    public SettlementRepository(IDbConnection db) => _db = db;

    /// Backed by pkg_settlement.open_batch (IN p_business_date, OUT p_batch_id).
    public async Task<decimal> OpenBatchAsync(DateTime businessDate, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_business_date", businessDate);
        p.Add("p_batch_id", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.open_batch", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("p_batch_id");
    }

    /// Backed by pkg_settlement.sweep_transactions
    /// (IN p_batch_id, IN p_business_date, OUT p_swept, OUT p_gross).
    public async Task<SweepResult> SweepTransactionsAsync(
        decimal batchId, DateTime businessDate, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_batch_id", batchId);
        p.Add("p_business_date", businessDate);
        p.Add("p_swept", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_gross", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.sweep_transactions", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new SweepResult(p.Get<decimal>("p_swept"), p.Get<decimal>("p_gross"));
    }

    /// Backed by pkg_settlement.price_interchange
    /// (IN p_batch_id, OUT p_priced, OUT p_interchange).
    public async Task<InterchangeResult> PriceInterchangeAsync(
        decimal batchId, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_batch_id", batchId);
        p.Add("p_priced", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_interchange", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.price_interchange", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new InterchangeResult(p.Get<decimal>("p_priced"), p.Get<decimal>("p_interchange"));
    }

    /// Backed by pkg_settlement.close_batch (IN p_batch_id, OUT p_net_total, OUT p_status).
    public async Task<BatchClose> CloseBatchAsync(decimal batchId, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_batch_id", batchId);
        p.Add("p_net_total", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_status", dbType: DbType.String, direction: ParameterDirection.Output, size: 30);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.close_batch", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new BatchClose(p.Get<decimal>("p_net_total"), p.Get<string>("p_status"));
    }

    /// Backed by pkg_settlement.reprice_batch (IN p_batch_id, IN p_reason, OUT p_repriced).
    public async Task<decimal> RepriceBatchAsync(
        decimal batchId, string reason, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_batch_id", batchId);
        p.Add("p_reason", reason);
        p.Add("p_repriced", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.reprice_batch", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("p_repriced");
    }

    /// Backed by the pkg_settlement.interchange_for FUNCTION.
    public async Task<decimal> InterchangeForAsync(
        string network, string mcc, decimal amount, DateTime onDate, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_network", network);
        p.Add("p_mcc", mcc);
        p.Add("p_amount", amount);
        p.Add("p_on_date", onDate);
        p.Add("result", dbType: DbType.Decimal, direction: ParameterDirection.ReturnValue);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_settlement.interchange_for", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("result");
    }

    /// Backed by pkg_settlement.batch_summary (IN p_business_date, OUT p_cursor).
    public async Task<IReadOnlyList<BatchSummaryRow>> BatchSummaryAsync(
        DateTime businessDate, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_business_date", businessDate);
        p.Add("p_cursor", dbType: DbType.Object, direction: ParameterDirection.Output);

        var rows = await _db.QueryAsync<BatchSummaryRow>(new CommandDefinition(
            "pkg_settlement.batch_summary", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return rows.AsList();
    }

    /// Backed by pkg_settlement.unsettled_transactions (IN p_older_than, OUT p_cursor).
    public async Task<IReadOnlyList<UnsettledRow>> UnsettledTransactionsAsync(
        DateTime olderThan, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_older_than", olderThan);
        p.Add("p_cursor", dbType: DbType.Object, direction: ParameterDirection.Output);

        var rows = await _db.QueryAsync<UnsettledRow>(new CommandDefinition(
            "pkg_settlement.unsettled_transactions", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return rows.AsList();
    }
}
