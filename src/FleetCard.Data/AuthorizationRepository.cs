using System.Data;
using Dapper;

namespace FleetCard.Data;

/// <summary>
/// The real-time authorization path.
///
/// TODAY this class decides nothing. Every method marshals parameters into
/// <c>PKG_AUTHORIZATION</c> (see <c>sql/02_pkg_authorization.sql</c>) and reads
/// the answer back out. The card controls, MCC acceptance policy, velocity
/// windows, odometer plausibility checks, tank-capacity sanity and the
/// partial-approval rules are all 200-odd lines of PL/SQL that no .NET
/// developer can read, test, or change.
/// </summary>
public sealed class AuthorizationRepository
{
    private readonly IDbConnection _db;

    public AuthorizationRepository(IDbConnection db) => _db = db;

    /// Backed by pkg_authorization.authorize — 11 parameters, four of them OUT.
    public async Task<AuthDecision> AuthorizeAsync(
        decimal cardId,
        decimal merchantId,
        decimal amount,
        decimal? gallons,
        decimal? odometer,
        string? driverId,
        string? productCode,
        CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_card_id", cardId);
        p.Add("p_merchant_id", merchantId);
        p.Add("p_amount", amount);
        p.Add("p_gallons", gallons);
        p.Add("p_odometer", odometer);
        p.Add("p_driver_id", driverId);
        p.Add("p_product_code", productCode);
        p.Add("p_auth_id", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_decision", dbType: DbType.String, direction: ParameterDirection.Output, size: 20);
        p.Add("p_approved_amt", dbType: DbType.Decimal, direction: ParameterDirection.Output);
        p.Add("p_reason", dbType: DbType.String, direction: ParameterDirection.Output, size: 60);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.authorize", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return new AuthDecision(
            p.Get<decimal>("p_auth_id"),
            p.Get<string>("p_decision"),
            p.Get<decimal>("p_approved_amt"),
            p.Get<string?>("p_reason"));
    }

    /// Backed by pkg_authorization.reverse_authorization
    /// (IN p_auth_id, IN p_reason, OUT p_released).
    public async Task<decimal> ReverseAuthorizationAsync(
        decimal authId, string reason, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_auth_id", authId);
        p.Add("p_reason", reason);
        p.Add("p_released", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.reverse_authorization", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("p_released");
    }

    /// Backed by pkg_authorization.capture_authorization
    /// (IN p_auth_id, IN p_final_amount, IN p_tax_amount, OUT p_txn_id).
    public async Task<decimal?> CaptureAuthorizationAsync(
        decimal authId, decimal finalAmount, decimal taxAmount, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_auth_id", authId);
        p.Add("p_final_amount", finalAmount);
        p.Add("p_tax_amount", taxAmount);
        p.Add("p_txn_id", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.capture_authorization", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal?>("p_txn_id");
    }

    /// Backed by the pkg_authorization.available_credit FUNCTION.
    public async Task<decimal> AvailableCreditAsync(decimal customerId, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("result", dbType: DbType.Decimal, direction: ParameterDirection.ReturnValue);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.available_credit", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("result");
    }

    /// Backed by the pkg_authorization.mcc_allowed FUNCTION.
    public async Task<string> MccAllowedAsync(
        decimal customerId, string mcc, decimal amount, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_mcc", mcc);
        p.Add("p_amount", amount);
        p.Add("result", dbType: DbType.String, direction: ParameterDirection.ReturnValue, size: 30);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.mcc_allowed", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<string>("result");
    }

    /// Backed by pkg_authorization.roll_velocity_window
    /// (IN p_card_id, IN p_as_of, OUT p_windows).
    public async Task<decimal> RollVelocityWindowAsync(
        decimal cardId, DateTime asOf, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_card_id", cardId);
        p.Add("p_as_of", asOf);
        p.Add("p_windows", dbType: DbType.Decimal, direction: ParameterDirection.Output);

        await _db.ExecuteAsync(new CommandDefinition(
            "pkg_authorization.roll_velocity_window", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return p.Get<decimal>("p_windows");
    }

    /// Backed by pkg_authorization.declined_authorizations
    /// (IN p_customer_id, IN p_from, OUT p_cursor SYS_REFCURSOR).
    public async Task<IReadOnlyList<DeclinedAuthRow>> DeclinedAuthorizationsAsync(
        decimal customerId, DateTime from, CancellationToken ct = default)
    {
        var p = new DynamicParameters();
        p.Add("p_customer_id", customerId);
        p.Add("p_from", from);
        p.Add("p_cursor", dbType: DbType.Object, direction: ParameterDirection.Output);

        var rows = await _db.QueryAsync<DeclinedAuthRow>(new CommandDefinition(
            "pkg_authorization.declined_authorizations", p,
            commandType: CommandType.StoredProcedure, cancellationToken: ct));

        return rows.AsList();
    }
}
