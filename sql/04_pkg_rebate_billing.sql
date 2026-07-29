-- ─────────────────────────────────────────────────────────────
--  PKG_REBATE_BILLING — what the customer is actually charged.
--
--  Volume rebates are tiered and MARGINAL: a customer who buys 18,000 gallons
--  earns the tier-1 rate on the first slice, tier-2 on the next, and so on —
--  not the top rate on everything. That single rule is the one most often got
--  wrong when this logic is reimplemented, which is exactly why it is worth
--  moving somewhere it can be unit-tested.
--
--  Billing then rolls fuel, tax, fees and the rebate into an invoice, in the
--  customer's currency, at the rate on the closing date.
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE PACKAGE pkg_rebate_billing IS

  FUNCTION convert_amount(
      p_amount   IN NUMBER,
      p_from_ccy IN VARCHAR2,
      p_to_ccy   IN VARCHAR2,
      p_on_date  IN DATE) RETURN NUMBER;

  FUNCTION tiered_rebate(
      p_rebate_plan_id IN NUMBER,
      p_volume         IN NUMBER) RETURN NUMBER;

  PROCEDURE accrue_rebate(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_volume      OUT NUMBER,
      p_amount      OUT NUMBER,
      p_accrual_id  OUT NUMBER);

  PROCEDURE generate_invoice(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_invoice_id  OUT NUMBER,
      p_amount_due  OUT NUMBER);

  PROCEDURE apply_rebate_to_invoice(
      p_invoice_id IN  NUMBER,
      p_accrual_id IN  NUMBER,
      p_new_due    OUT NUMBER);

  PROCEDURE spend_by_vehicle(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_cursor      OUT SYS_REFCURSOR);

  PROCEDURE rebate_statement(
      p_customer_id IN  NUMBER,
      p_cursor      OUT SYS_REFCURSOR);

END pkg_rebate_billing;
/

CREATE OR REPLACE PACKAGE BODY pkg_rebate_billing IS

  -- Convert at the mid rate on the day, loaded by the programme spread. Falls
  -- back to the most recent rate on or before the date — weekends and holidays
  -- have no fixing.
  FUNCTION convert_amount(
      p_amount   IN NUMBER,
      p_from_ccy IN VARCHAR2,
      p_to_ccy   IN VARCHAR2,
      p_on_date  IN DATE
  ) RETURN NUMBER IS
    v_mid    NUMBER;
    v_spread NUMBER;
  BEGIN
    IF p_from_ccy = p_to_ccy THEN
      RETURN p_amount;
    END IF;

    BEGIN
      SELECT mid_rate, spread_bps
        INTO v_mid, v_spread
        FROM fx_rates
       WHERE from_ccy = p_from_ccy
         AND to_ccy = p_to_ccy
         AND rate_date = TRUNC(p_on_date);
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        BEGIN
          SELECT mid_rate, spread_bps
            INTO v_mid, v_spread
            FROM fx_rates
           WHERE from_ccy = p_from_ccy
             AND to_ccy = p_to_ccy
             AND rate_date = (SELECT MAX(rate_date)
                                FROM fx_rates
                               WHERE from_ccy = p_from_ccy
                                 AND to_ccy = p_to_ccy
                                 AND rate_date <= TRUNC(p_on_date));
        EXCEPTION
          WHEN NO_DATA_FOUND THEN
            INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
              VALUES (seq_exception_id.NEXTVAL, 'FX', 0, 'ERROR', 'NO_FX_RATE',
                      p_from_ccy || '/' || p_to_ccy || ' on ' || TO_CHAR(p_on_date, 'YYYY-MM-DD'), SYSDATE);
            RETURN p_amount;
        END;
    END;

    RETURN ROUND(p_amount * v_mid * (1 - v_spread / 10000), 2);
  END convert_amount;

  -- Marginal tier walk. Each tier earns its own rate on the slice of volume
  -- that falls inside it.
  FUNCTION tiered_rebate(
      p_rebate_plan_id IN NUMBER,
      p_volume         IN NUMBER
  ) RETURN NUMBER IS
    CURSOR c_tiers IS
      SELECT from_volume, to_volume, rate_per_unit
        FROM rebate_tiers
       WHERE rebate_plan_id = p_rebate_plan_id
       ORDER BY from_volume;

    v_total     NUMBER := 0;
    v_slice     NUMBER;
    v_ceiling   NUMBER;
  BEGIN
    IF p_volume IS NULL OR p_volume <= 0 THEN
      RETURN 0;
    END IF;

    FOR t IN c_tiers LOOP
      EXIT WHEN t.from_volume >= p_volume;

      v_ceiling := NVL(t.to_volume, p_volume);
      IF v_ceiling > p_volume THEN
        v_ceiling := p_volume;
      END IF;

      v_slice := v_ceiling - t.from_volume;
      IF v_slice > 0 THEN
        v_total := v_total + (v_slice * t.rate_per_unit);
      END IF;
    END LOOP;

    RETURN ROUND(v_total, 2);
  END tiered_rebate;

  -- Total a customer's settled volume over a period and book the rebate.
  PROCEDURE accrue_rebate(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_volume      OUT NUMBER,
      p_amount      OUT NUMBER,
      p_accrual_id  OUT NUMBER
  ) IS
    v_plan_id NUMBER;
  BEGIN
    SELECT rebate_plan_id INTO v_plan_id
      FROM customers
     WHERE customer_id = p_customer_id;

    SELECT NVL(SUM(t.gallons), 0)
      INTO p_volume
      FROM transactions t
      JOIN cards c ON c.card_id = t.card_id
     WHERE c.customer_id = p_customer_id
       AND t.status = 'SETTLED'
       AND t.posted_at BETWEEN p_from AND p_to;

    IF v_plan_id IS NULL THEN
      p_amount := 0;
      p_accrual_id := NULL;
      RETURN;
    END IF;

    p_amount := tiered_rebate(v_plan_id, p_volume);

    SELECT seq_accrual_id.NEXTVAL INTO p_accrual_id FROM dual;

    INSERT INTO rebate_accruals(accrual_id, customer_id, period_start, period_end,
                                volume, amount, status)
      VALUES (p_accrual_id, p_customer_id, p_from, p_to, p_volume, p_amount, 'ACCRUED');

    INSERT INTO audit_log(audit_id, entity_type, entity_id, action, detail, logged_at)
      VALUES (seq_audit_id.NEXTVAL, 'REBATE', p_accrual_id, 'ACCRUED',
              p_volume || ' units → ' || p_amount, SYSDATE);
  END accrue_rebate;

  -- Roll the period into an invoice, converting anything settled in another
  -- currency at the closing date's rate.
  PROCEDURE generate_invoice(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_invoice_id  OUT NUMBER,
      p_amount_due  OUT NUMBER
  ) IS
    CURSOR c_lines IS
      SELECT t.fuel_amount, t.tax_amount, t.currency
        FROM transactions t
        JOIN cards c ON c.card_id = t.card_id
       WHERE c.customer_id = p_customer_id
         AND t.status = 'SETTLED'
         AND t.posted_at BETWEEN p_from AND p_to;

    v_fuel  NUMBER := 0;
    v_tax   NUMBER := 0;
    v_fee   NUMBER := 0;
    v_ccy   VARCHAR2(3) := 'USD';
    v_count NUMBER := 0;
  BEGIN
    FOR l IN c_lines LOOP
      v_fuel  := v_fuel + convert_amount(l.fuel_amount, l.currency, v_ccy, p_to);
      v_tax   := v_tax  + convert_amount(l.tax_amount,  l.currency, v_ccy, p_to);
      v_count := v_count + 1;
    END LOOP;

    -- Programme fee: a flat per-transaction charge, waived above 500 fills.
    IF v_count > 500 THEN
      v_fee := 0;
    ELSE
      v_fee := v_count * 0.35;
    END IF;

    SELECT seq_invoice_id.NEXTVAL INTO p_invoice_id FROM dual;
    p_amount_due := ROUND(v_fuel + v_tax + v_fee, 2);

    INSERT INTO invoices(invoice_id, customer_id, period_start, period_end, fuel_total,
                         tax_total, fee_total, rebate_total, amount_due, currency, status)
      VALUES (p_invoice_id, p_customer_id, p_from, p_to, v_fuel, v_tax, v_fee, 0,
              p_amount_due, v_ccy, 'DRAFT');
  END generate_invoice;

  -- Net an accrued rebate off a draft invoice, once.
  PROCEDURE apply_rebate_to_invoice(
      p_invoice_id IN  NUMBER,
      p_accrual_id IN  NUMBER,
      p_new_due    OUT NUMBER
  ) IS
    v_rebate NUMBER;
    v_status VARCHAR2(20);
  BEGIN
    SELECT amount, status INTO v_rebate, v_status
      FROM rebate_accruals
     WHERE accrual_id = p_accrual_id;

    IF v_status = 'APPLIED' THEN
      INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
        VALUES (seq_exception_id.NEXTVAL, 'REBATE', p_accrual_id, 'ERROR', 'REBATE_DOUBLE_APPLIED',
                'already applied before invoice ' || p_invoice_id, SYSDATE);
      SELECT amount_due INTO p_new_due FROM invoices WHERE invoice_id = p_invoice_id;
      RETURN;
    END IF;

    UPDATE invoices
       SET rebate_total = v_rebate,
           amount_due   = GREATEST(amount_due - v_rebate, 0),
           status       = 'ISSUED'
     WHERE invoice_id = p_invoice_id;

    UPDATE rebate_accruals
       SET status = 'APPLIED'
     WHERE accrual_id = p_accrual_id;

    SELECT amount_due INTO p_new_due
      FROM invoices
     WHERE invoice_id = p_invoice_id;
  END apply_rebate_to_invoice;

  -- Spend broken out per vehicle — the report fleet managers actually open.
  PROCEDURE spend_by_vehicle(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_to          IN  DATE,
      p_cursor      OUT SYS_REFCURSOR
  ) IS
  BEGIN
    OPEN p_cursor FOR
      SELECT v.vehicle_id,
             v.plate,
             v.fuel_type,
             COUNT(t.txn_id)              AS fill_count,
             NVL(SUM(t.gallons), 0)       AS gallons,
             NVL(SUM(t.gross_amount), 0)  AS spend
        FROM vehicles v
        JOIN card_vehicle cv ON cv.vehicle_id = v.vehicle_id
        JOIN transactions t ON t.card_id = cv.card_id
       WHERE v.customer_id = p_customer_id
         AND t.posted_at BETWEEN p_from AND p_to
       GROUP BY v.vehicle_id, v.plate, v.fuel_type
       ORDER BY spend DESC;
  END spend_by_vehicle;

  -- Every accrual a customer has, newest period first.
  PROCEDURE rebate_statement(
      p_customer_id IN  NUMBER,
      p_cursor      OUT SYS_REFCURSOR
  ) IS
  BEGIN
    OPEN p_cursor FOR
      SELECT r.accrual_id,
             r.period_start,
             r.period_end,
             r.volume,
             r.amount,
             r.status
        FROM rebate_accruals r
       WHERE r.customer_id = p_customer_id
       ORDER BY r.period_start DESC;
  END rebate_statement;

END pkg_rebate_billing;
/
