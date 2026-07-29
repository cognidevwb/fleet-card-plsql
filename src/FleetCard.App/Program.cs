using System.Data;
using FleetCard.Data;

// Wires the fleet-card data layer.
//
// In production the host supplies an Oracle connection; this sample builds the
// object graph and reports what is registered, so the project compiles and runs
// with no database present.

IDbConnection? db = null;

var authorization = new AuthorizationRepository(db!);
var settlement = new SettlementRepository(db!);
var rebates = new RebateBillingRepository(db!);

Console.WriteLine("Fleet card platform — data access wired:");
Console.WriteLine($"  {nameof(AuthorizationRepository)}   → PKG_AUTHORIZATION   (sql/02)");
Console.WriteLine($"  {nameof(SettlementRepository)}      → PKG_SETTLEMENT      (sql/03)");
Console.WriteLine($"  {nameof(RebateBillingRepository)}   → PKG_REBATE_BILLING  (sql/04)");
Console.WriteLine();
Console.WriteLine($"{authorization.GetType().Name}, {settlement.GetType().Name}, "
                + $"{rebates.GetType().Name} registered.");
Console.WriteLine("Authorization, settlement and rebate logic all live in PL/SQL today.");
