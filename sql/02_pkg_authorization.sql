-- ─────────────────────────────────────────────────────────────
--  PKG_AUTHORIZATION — the real-time decision path.
--
--  This is the hot path of a fuel-card programme. Every swipe at a pump lands
--  here and has milliseconds to decide. Twenty years of rules have accumulated
--  in it: card state, customer credit, MCC acceptance policy, per-transaction
--  and daily limits, rolling velocity windows, tank-capacity sanity, odometer
--  plausibility, driver-ID enforcement, and a partial-approval path for when
--  the requested amount is over the line but some of it is still good.
--
--  Nothing in the calling application knows any of it.
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE PACKAGE pkg_authorization IS

  -- Raised when the card cannot be used at all; the handler converts it into a
  -- decline decision rather than letting it reach the caller.
  card_unusable EXCEPTION;

  PROCEDURE authorize(
      p_card_id      IN  NUMBER,
      p_merchant_id  IN  NUMBER,
      p_amount       IN  NUMBER,
      p_gallons      IN  NUMBER,
      p_odometer     IN  NUMBER,
      p_driver_id    IN  VARCHAR2,
      p_product_code IN  VARCHAR2,
      p_auth_id      OUT NUMBER,
      p_decision     OUT VARCHAR2,
      p_approved_amt OUT NUMBER,
      p_reason       OUT VARCHAR2);

  PROCEDURE reverse_authorization(
      p_auth_id   IN  NUMBER,
      p_reason    IN  VARCHAR2,
      p_released  OUT NUMBER);

  PROCEDURE capture_authorization(
      p_auth_id      IN  NUMBER,
      p_final_amount IN  NUMBER,
      p_tax_amount   IN  NUMBER,
      p_txn_id       OUT NUMBER);

  FUNCTION available_credit(p_customer_id IN NUMBER) RETURN NUMBER;

  FUNCTION mcc_allowed(
      p_customer_id IN NUMBER,
      p_mcc         IN VARCHAR2,
      p_amount      IN NUMBER) RETURN VARCHAR2;

  PROCEDURE roll_velocity_window(
      p_card_id    IN  NUMBER,
      p_as_of      IN  DATE,
      p_windows    OUT NUMBER);

  PROCEDURE declined_authorizations(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_cursor      OUT SYS_REFCURSOR);

END pkg_authorization;
/

CREATE OR REPLACE PACKAGE BODY pkg_authorization IS

  -- Velocity windows are 24h buckets anchored at midnight.
  FUNCTION window_of(p_when IN DATE) RETURN DATE IS
  BEGIN
    RETURN TRUNC(p_when);
  END window_of;

  -- Credit still open to a customer: their limit less current exposure less
  -- anything held by live authorizations that have not captured yet.
  FUNCTION available_credit(p_customer_id IN NUMBER) RETURN NUMBER IS
    v_limit    NUMBER := 0;
    v_exposure NUMBER := 0;
    v_held     NUMBER := 0;
  BEGIN
    SELECT credit_limit, exposure
      INTO v_limit, v_exposure
      FROM customers
     WHERE customer_id = p_customer_id;

    SELECT NVL(SUM(a.hold_amount), 0)
      INTO v_held
      FROM auth_requests a
      JOIN cards c ON c.card_id = a.card_id
     WHERE c.customer_id = p_customer_id
       AND a.decision = 'APPROVED'
       AND a.hold_amount > 0;

    RETURN v_limit - v_exposure - v_held;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RETURN 0;
  END available_credit;

  -- Acceptance policy for one MCC. Explicit policy wins; with none on file the
  -- programme default is to accept fuel and truck-stop MCCs only.
  FUNCTION mcc_allowed(
      p_customer_id IN NUMBER,
      p_mcc         IN VARCHAR2,
      p_amount      IN NUMBER
  ) RETURN VARCHAR2 IS
    v_allowed CHAR(1);
    v_max     NUMBER;
  BEGIN
    SELECT allowed, max_amount
      INTO v_allowed, v_max
      FROM mcc_policy
     WHERE customer_id = p_customer_id
       AND mcc = p_mcc;

    IF v_allowed <> 'Y' THEN
      RETURN 'MCC_BLOCKED';
    END IF;

    IF v_max IS NOT NULL AND p_amount > v_max THEN
      RETURN 'MCC_AMOUNT_EXCEEDED';
    END IF;

    RETURN 'OK';
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      IF p_mcc IN ('5541', '5542', '5499') THEN
        RETURN 'OK';
      ELSE
        RETURN 'MCC_NOT_IN_POLICY';
      END IF;
  END mcc_allowed;

  -- ── the decision ───────────────────────────────────────────────────────────
  PROCEDURE authorize(
      p_card_id      IN  NUMBER,
      p_merchant_id  IN  NUMBER,
      p_amount       IN  NUMBER,
      p_gallons      IN  NUMBER,
      p_odometer     IN  NUMBER,
      p_driver_id    IN  VARCHAR2,
      p_product_code IN  VARCHAR2,
      p_auth_id      OUT NUMBER,
      p_decision     OUT VARCHAR2,
      p_approved_amt OUT NUMBER,
      p_reason       OUT VARCHAR2
  ) IS
    v_customer_id   NUMBER;
    v_card_status   VARCHAR2(20);
    v_expires       DATE;
    v_daily_limit   NUMBER;
    v_txn_limit     NUMBER;
    v_needs_odo     CHAR(1);
    v_needs_driver  CHAR(1);
    v_cust_status   VARCHAR2(20);
    v_mcc           VARCHAR2(4);
    v_in_network    CHAR(1);
    v_mcc_verdict   VARCHAR2(30);
    v_window        DATE := window_of(SYSDATE);
    v_day_amount    NUMBER := 0;
    v_day_count     NUMBER := 0;
    v_day_gallons   NUMBER := 0;
    v_tank          NUMBER := 0;
    v_last_odo      NUMBER := 0;
    v_available     NUMBER := 0;
    v_approved      NUMBER := 0;
  BEGIN
    p_decision     := 'DECLINED';
    p_approved_amt := 0;
    p_reason       := NULL;

    SELECT seq_auth_id.NEXTVAL INTO p_auth_id FROM dual;

    -- ① the card itself
    BEGIN
      SELECT customer_id, status, expires_on, daily_limit, txn_limit,
             requires_odo, requires_driver
        INTO v_customer_id, v_card_status, v_expires, v_daily_limit, v_txn_limit,
             v_needs_odo, v_needs_driver
        FROM cards
       WHERE card_id = p_card_id;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        p_reason := 'CARD_NOT_FOUND';
        RAISE card_unusable;
    END;

    IF v_card_status <> 'ACTIVE' THEN
      p_reason := 'CARD_' || v_card_status;
      RAISE card_unusable;
    END IF;

    IF v_expires IS NOT NULL AND v_expires < TRUNC(SYSDATE) THEN
      p_reason := 'CARD_EXPIRED';
      RAISE card_unusable;
    END IF;

    -- ② the customer
    SELECT status INTO v_cust_status
      FROM customers
     WHERE customer_id = v_customer_id;

    IF v_cust_status = 'SUSPENDED' THEN
      p_reason := 'ACCOUNT_SUSPENDED';
      RAISE card_unusable;
    END IF;

    -- ③ where the swipe happened
    SELECT mcc, in_network INTO v_mcc, v_in_network
      FROM merchants
     WHERE merchant_id = p_merchant_id;

    v_mcc_verdict := mcc_allowed(v_customer_id, v_mcc, p_amount);
    IF v_mcc_verdict <> 'OK' THEN
      p_reason := v_mcc_verdict;
      RAISE card_unusable;
    END IF;

    -- ④ attendant-entered data the programme insists on
    IF v_needs_driver = 'Y' AND (p_driver_id IS NULL OR LENGTH(TRIM(p_driver_id)) = 0) THEN
      p_reason := 'DRIVER_ID_REQUIRED';
      RAISE card_unusable;
    END IF;

    IF v_needs_odo = 'Y' AND p_odometer IS NULL THEN
      p_reason := 'ODOMETER_REQUIRED';
      RAISE card_unusable;
    END IF;

    -- ⑤ odometer plausibility — a reading that goes backwards, or jumps further
    --    than any vehicle could travel between fills, is a cloned-card signal.
    IF p_odometer IS NOT NULL THEN
      BEGIN
        SELECT NVL(MAX(v.last_odometer), 0), NVL(MAX(v.tank_capacity), 0)
          INTO v_last_odo, v_tank
          FROM vehicles v
          JOIN card_vehicle cv ON cv.vehicle_id = v.vehicle_id
         WHERE cv.card_id = p_card_id;
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          v_last_odo := 0;
          v_tank := 0;
      END;

      IF v_last_odo > 0 AND p_odometer < v_last_odo THEN
        INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
          VALUES (seq_exception_id.NEXTVAL, 'CARD', p_card_id, 'WARN', 'ODO_REGRESSION',
                  'reading ' || p_odometer || ' below last ' || v_last_odo, SYSDATE);
      ELSIF v_last_odo > 0 AND (p_odometer - v_last_odo) > 5000 THEN
        p_reason := 'ODOMETER_IMPLAUSIBLE';
        RAISE card_unusable;
      END IF;
    END IF;

    -- ⑥ tank capacity — you cannot put 90 gallons into a 70-gallon tank.
    IF p_gallons IS NOT NULL AND v_tank > 0 AND p_gallons > v_tank * 1.1 THEN
      p_reason := 'EXCEEDS_TANK_CAPACITY';
      RAISE card_unusable;
    END IF;

    -- ⑦ rolling velocity for today
    BEGIN
      SELECT txn_count, amount_total, gallons_total
        INTO v_day_count, v_day_amount, v_day_gallons
        FROM velocity_counters
       WHERE card_id = p_card_id
         AND window_start = v_window;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        v_day_count := 0; v_day_amount := 0; v_day_gallons := 0;
    END;

    IF v_day_count >= 12 THEN
      p_reason := 'VELOCITY_COUNT';
      RAISE card_unusable;
    END IF;

    -- ⑧ limits, and the partial-approval path. Over the per-transaction limit
    --    is a hard stop; over the DAILY limit approves what is left, because a
    --    driver stranded at a pump costs the customer more than the overage.
    IF p_amount > v_txn_limit THEN
      p_reason := 'OVER_TXN_LIMIT';
      RAISE card_unusable;
    END IF;

    v_approved := p_amount;
    IF v_day_amount + p_amount > v_daily_limit THEN
      v_approved := v_daily_limit - v_day_amount;
      IF v_approved <= 0 THEN
        p_reason := 'DAILY_LIMIT_REACHED';
        RAISE card_unusable;
      END IF;
      p_decision := 'PARTIAL';
      p_reason   := 'DAILY_LIMIT_PARTIAL';
    ELSE
      p_decision := 'APPROVED';
    END IF;

    -- ⑨ credit
    v_available := available_credit(v_customer_id);
    IF v_available < v_approved THEN
      IF v_available <= 0 THEN
        p_reason := 'INSUFFICIENT_CREDIT';
        RAISE card_unusable;
      END IF;
      v_approved := v_available;
      p_decision := 'PARTIAL';
      p_reason   := 'CREDIT_PARTIAL';
    END IF;

    -- ⑩ out-of-network surcharge exposure is held on top of the sale
    IF v_in_network = 'N' THEN
      v_approved := ROUND(v_approved * 0.98, 2);
    END IF;

    p_approved_amt := v_approved;

    INSERT INTO auth_requests(auth_id, card_id, merchant_id, requested_at, amount, gallons,
                              odometer, driver_id, product_code, decision, decline_reason, hold_amount)
      VALUES (p_auth_id, p_card_id, p_merchant_id, SYSDATE, p_amount, p_gallons,
              p_odometer, p_driver_id, p_product_code, p_decision, p_reason, v_approved);

    MERGE INTO velocity_counters vc
    USING (SELECT p_card_id AS card_id, v_window AS window_start FROM dual) src
       ON (vc.card_id = src.card_id AND vc.window_start = src.window_start)
     WHEN MATCHED THEN
       UPDATE SET txn_count     = vc.txn_count + 1,
                  amount_total  = vc.amount_total + v_approved,
                  gallons_total = vc.gallons_total + NVL(p_gallons, 0)
     WHEN NOT MATCHED THEN
       INSERT (card_id, window_start, txn_count, amount_total, gallons_total)
       VALUES (p_card_id, v_window, 1, v_approved, NVL(p_gallons, 0));

    UPDATE customers
       SET exposure = exposure + v_approved
     WHERE customer_id = v_customer_id;

  EXCEPTION
    WHEN card_unusable THEN
      p_decision     := 'DECLINED';
      p_approved_amt := 0;
      INSERT INTO auth_requests(auth_id, card_id, merchant_id, requested_at, amount, gallons,
                                odometer, driver_id, product_code, decision, decline_reason, hold_amount)
        VALUES (p_auth_id, p_card_id, p_merchant_id, SYSDATE, p_amount, p_gallons,
                p_odometer, p_driver_id, p_product_code, 'DECLINED', p_reason, 0);
  END authorize;

  -- Release a hold that will never capture.
  PROCEDURE reverse_authorization(
      p_auth_id  IN  NUMBER,
      p_reason   IN  VARCHAR2,
      p_released OUT NUMBER
  ) IS
    v_card_id     NUMBER;
    v_hold        NUMBER;
    v_customer_id NUMBER;
  BEGIN
    SELECT card_id, hold_amount INTO v_card_id, v_hold
      FROM auth_requests
     WHERE auth_id = p_auth_id;

    SELECT customer_id INTO v_customer_id
      FROM cards
     WHERE card_id = v_card_id;

    UPDATE auth_requests
       SET decision       = 'REVERSED',
           decline_reason = p_reason,
           hold_amount    = 0
     WHERE auth_id = p_auth_id;

    UPDATE customers
       SET exposure = GREATEST(exposure - v_hold, 0)
     WHERE customer_id = v_customer_id;

    UPDATE velocity_counters
       SET txn_count    = GREATEST(txn_count - 1, 0),
           amount_total = GREATEST(amount_total - v_hold, 0)
     WHERE card_id = v_card_id
       AND window_start = window_of(SYSDATE);

    p_released := v_hold;

    INSERT INTO audit_log(audit_id, entity_type, entity_id, action, detail, logged_at)
      VALUES (seq_audit_id.NEXTVAL, 'AUTH', p_auth_id, 'REVERSED', p_reason, SYSDATE);
  END reverse_authorization;

  -- Turn an approved hold into a posted transaction.
  PROCEDURE capture_authorization(
      p_auth_id      IN  NUMBER,
      p_final_amount IN  NUMBER,
      p_tax_amount   IN  NUMBER,
      p_txn_id       OUT NUMBER
  ) IS
    v_card_id     NUMBER;
    v_merchant_id NUMBER;
    v_hold        NUMBER;
    v_gallons     NUMBER;
    v_decision    VARCHAR2(20);
    v_customer_id NUMBER;
    v_ccy         VARCHAR2(3);
  BEGIN
    SELECT card_id, merchant_id, hold_amount, gallons, decision
      INTO v_card_id, v_merchant_id, v_hold, v_gallons, v_decision
      FROM auth_requests
     WHERE auth_id = p_auth_id;

    IF v_decision NOT IN ('APPROVED', 'PARTIAL') THEN
      INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
        VALUES (seq_exception_id.NEXTVAL, 'AUTH', p_auth_id, 'ERROR', 'CAPTURE_WITHOUT_APPROVAL',
                'decision was ' || v_decision, SYSDATE);
      p_txn_id := NULL;
      RETURN;
    END IF;

    SELECT c.customer_id, m.settlement_ccy
      INTO v_customer_id, v_ccy
      FROM cards c
      JOIN merchants m ON m.merchant_id = v_merchant_id
     WHERE c.card_id = v_card_id;

    SELECT seq_txn_id.NEXTVAL INTO p_txn_id FROM dual;

    INSERT INTO transactions(txn_id, auth_id, card_id, merchant_id, posted_at, gross_amount,
                             fuel_amount, tax_amount, gallons, currency, status, batch_id)
      VALUES (p_txn_id, p_auth_id, v_card_id, v_merchant_id, SYSDATE, p_final_amount,
              p_final_amount - NVL(p_tax_amount, 0), NVL(p_tax_amount, 0), v_gallons,
              v_ccy, 'POSTED', NULL);

    -- The hold becomes real spend; the difference goes back to the customer.
    UPDATE customers
       SET exposure = exposure - v_hold + p_final_amount
     WHERE customer_id = v_customer_id;

    UPDATE auth_requests
       SET hold_amount = 0,
           decision    = 'CAPTURED'
     WHERE auth_id = p_auth_id;
  END capture_authorization;

  -- Housekeeping: drop velocity buckets older than 30 days.
  PROCEDURE roll_velocity_window(
      p_card_id IN  NUMBER,
      p_as_of   IN  DATE,
      p_windows OUT NUMBER
  ) IS
  BEGIN
    DELETE FROM velocity_counters
     WHERE card_id = p_card_id
       AND window_start < TRUNC(p_as_of) - 30;

    p_windows := SQL%ROWCOUNT;
  END roll_velocity_window;

  -- Everything a customer was turned down for, newest first.
  PROCEDURE declined_authorizations(
      p_customer_id IN  NUMBER,
      p_from        IN  DATE,
      p_cursor      OUT SYS_REFCURSOR
  ) IS
  BEGIN
    OPEN p_cursor FOR
      SELECT a.auth_id,
             a.requested_at,
             a.amount,
             a.decline_reason,
             m.name AS merchant_name,
             m.mcc,
             c.pan_last4
        FROM auth_requests a
        JOIN cards c ON c.card_id = a.card_id
        JOIN merchants m ON m.merchant_id = a.merchant_id
       WHERE c.customer_id = p_customer_id
         AND a.decision = 'DECLINED'
         AND a.requested_at >= p_from
       ORDER BY a.requested_at DESC;
  END declined_authorizations;

END pkg_authorization;
/
