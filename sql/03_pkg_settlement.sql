-- ─────────────────────────────────────────────────────────────
--  PKG_SETTLEMENT — the nightly cycle.
--
--  Closes the business day: sweeps posted transactions into a batch, prices
--  interchange per network and MCC against the rate table in force on the day,
--  nets the batch, and hands exceptions to the queue rather than failing the
--  run. Cursor-driven, because it was written before anyone worried about
--  set-based rewrites, and it has been too load-bearing to touch since.
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE PACKAGE pkg_settlement IS

  PROCEDURE open_batch(
      p_business_date IN  DATE,
      p_batch_id      OUT NUMBER);

  PROCEDURE sweep_transactions(
      p_batch_id      IN  NUMBER,
      p_business_date IN  DATE,
      p_swept         OUT NUMBER,
      p_gross         OUT NUMBER);

  PROCEDURE price_interchange(
      p_batch_id     IN  NUMBER,
      p_priced       OUT NUMBER,
      p_interchange  OUT NUMBER);

  PROCEDURE close_batch(
      p_batch_id  IN  NUMBER,
      p_net_total OUT NUMBER,
      p_status    OUT VARCHAR2);

  PROCEDURE reprice_batch(
      p_batch_id  IN  NUMBER,
      p_reason    IN  VARCHAR2,
      p_repriced  OUT NUMBER);

  FUNCTION interchange_for(
      p_network IN VARCHAR2,
      p_mcc     IN VARCHAR2,
      p_amount  IN NUMBER,
      p_on_date IN DATE) RETURN NUMBER;

  PROCEDURE batch_summary(
      p_business_date IN  DATE,
      p_cursor        OUT SYS_REFCURSOR);

  PROCEDURE unsettled_transactions(
      p_older_than IN  DATE,
      p_cursor     OUT SYS_REFCURSOR);

END pkg_settlement;
/

CREATE OR REPLACE PACKAGE BODY pkg_settlement IS

  -- Open the day. One batch per business date; re-opening a closed date is an
  -- exception, not a second batch.
  PROCEDURE open_batch(
      p_business_date IN  DATE,
      p_batch_id      OUT NUMBER
  ) IS
    v_existing NUMBER;
    v_status   VARCHAR2(20);
  BEGIN
    BEGIN
      SELECT batch_id, status INTO v_existing, v_status
        FROM settlement_batches
       WHERE business_date = TRUNC(p_business_date);

      IF v_status = 'CLOSED' THEN
        INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
          VALUES (seq_exception_id.NEXTVAL, 'BATCH', v_existing, 'ERROR', 'BATCH_ALREADY_CLOSED',
                  'settlement re-opened for ' || TO_CHAR(p_business_date, 'YYYY-MM-DD'), SYSDATE);
      END IF;

      p_batch_id := v_existing;
      RETURN;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        NULL; -- fall through and create it
    END;

    SELECT seq_batch_id.NEXTVAL INTO p_batch_id FROM dual;

    INSERT INTO settlement_batches(batch_id, business_date, status, txn_count,
                                   gross_total, interchange_tot, net_total)
      VALUES (p_batch_id, TRUNC(p_business_date), 'OPEN', 0, 0, 0, 0);

    INSERT INTO audit_log(audit_id, entity_type, entity_id, action, detail, logged_at)
      VALUES (seq_audit_id.NEXTVAL, 'BATCH', p_batch_id, 'OPENED',
              TO_CHAR(p_business_date, 'YYYY-MM-DD'), SYSDATE);
  END open_batch;

  -- Claim every posted, unbatched transaction for the day. Row by row on
  -- purpose: each one is validated before it is allowed into the batch, and a
  -- transaction that fails validation is queued rather than stopping the sweep.
  PROCEDURE sweep_transactions(
      p_batch_id      IN  NUMBER,
      p_business_date IN  DATE,
      p_swept         OUT NUMBER,
      p_gross         OUT NUMBER
  ) IS
    CURSOR c_pending IS
      SELECT t.txn_id, t.card_id, t.merchant_id, t.gross_amount, t.tax_amount,
             t.gallons, t.currency, m.in_network
        FROM transactions t
        JOIN merchants m ON m.merchant_id = t.merchant_id
       WHERE t.batch_id IS NULL
         AND t.status = 'POSTED'
         AND t.posted_at < TRUNC(p_business_date) + 1
       ORDER BY t.posted_at;

    v_count NUMBER := 0;
    v_gross NUMBER := 0;
  BEGIN
    FOR r IN c_pending LOOP
      -- A settlement-currency transaction that never got converted is a data
      -- problem upstream; queue it and leave it out of the batch.
      IF r.currency <> 'USD' THEN
        INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
          VALUES (seq_exception_id.NEXTVAL, 'TXN', r.txn_id, 'WARN', 'UNCONVERTED_CURRENCY',
                  r.currency || ' transaction reached settlement', SYSDATE);
        CONTINUE;
      END IF;

      IF r.gross_amount <= 0 THEN
        INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
          VALUES (seq_exception_id.NEXTVAL, 'TXN', r.txn_id, 'WARN', 'NON_POSITIVE_AMOUNT',
                  'gross ' || r.gross_amount, SYSDATE);
        CONTINUE;
      END IF;

      -- Fuel with no gallons is a pump-integration fault: it settles, but the
      -- rebate engine cannot use it, so flag it now while the txn is in hand.
      IF NVL(r.gallons, 0) = 0 THEN
        INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
          VALUES (seq_exception_id.NEXTVAL, 'TXN', r.txn_id, 'INFO', 'MISSING_GALLONS',
                  'settled without volume', SYSDATE);
      END IF;

      UPDATE transactions
         SET batch_id = p_batch_id,
             status   = 'BATCHED'
       WHERE txn_id = r.txn_id;

      v_count := v_count + 1;
      v_gross := v_gross + r.gross_amount;
    END LOOP;

    UPDATE settlement_batches
       SET txn_count   = v_count,
           gross_total = v_gross
     WHERE batch_id = p_batch_id;

    p_swept := v_count;
    p_gross := v_gross;
  END sweep_transactions;

  -- The rate in force for a network/MCC on a date. MCC-specific beats the
  -- network-wide default; nothing on file means the floor rate.
  FUNCTION interchange_for(
      p_network IN VARCHAR2,
      p_mcc     IN VARCHAR2,
      p_amount  IN NUMBER,
      p_on_date IN DATE
  ) RETURN NUMBER IS
    v_bps     NUMBER := 0;
    v_per_txn NUMBER := 0;
  BEGIN
    BEGIN
      SELECT basis_points, per_txn_fee
        INTO v_bps, v_per_txn
        FROM interchange_rates
       WHERE network = p_network
         AND mcc = p_mcc
         AND effective_from <= p_on_date
         AND (effective_to IS NULL OR effective_to >= p_on_date)
         AND ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        BEGIN
          SELECT basis_points, per_txn_fee
            INTO v_bps, v_per_txn
            FROM interchange_rates
           WHERE network = p_network
             AND mcc IS NULL
             AND effective_from <= p_on_date
             AND (effective_to IS NULL OR effective_to >= p_on_date)
             AND ROWNUM = 1;
        EXCEPTION
          WHEN NO_DATA_FOUND THEN
            v_bps := 15; v_per_txn := 0.05;
        END;
    END;

    RETURN ROUND(p_amount * (v_bps / 10000), 4) + v_per_txn;
  END interchange_for;

  -- Price every transaction in the batch. The running total is accumulated in
  -- PL/SQL rather than by a SUM, because each line's rate depends on the
  -- merchant's network and MCC as they were on the business date.
  PROCEDURE price_interchange(
      p_batch_id    IN  NUMBER,
      p_priced      OUT NUMBER,
      p_interchange OUT NUMBER
  ) IS
    CURSOR c_batch IS
      SELECT t.txn_id, t.gross_amount, m.network, m.mcc, b.business_date
        FROM transactions t
        JOIN merchants m ON m.merchant_id = t.merchant_id
        JOIN settlement_batches b ON b.batch_id = t.batch_id
       WHERE t.batch_id = p_batch_id;

    v_fee    NUMBER;
    v_total  NUMBER := 0;
    v_count  NUMBER := 0;
  BEGIN
    FOR r IN c_batch LOOP
      v_fee := interchange_for(r.network, r.mcc, r.gross_amount, r.business_date);
      v_total := v_total + v_fee;
      v_count := v_count + 1;
    END LOOP;

    UPDATE settlement_batches
       SET interchange_tot = v_total
     WHERE batch_id = p_batch_id;

    p_priced      := v_count;
    p_interchange := v_total;
  END price_interchange;

  -- Net the batch and shut it. A batch whose gross does not reconcile against
  -- its member transactions is closed anyway — but loudly.
  PROCEDURE close_batch(
      p_batch_id  IN  NUMBER,
      p_net_total OUT NUMBER,
      p_status    OUT VARCHAR2
  ) IS
    v_gross     NUMBER;
    v_inter     NUMBER;
    v_recount   NUMBER;
    v_regross   NUMBER;
  BEGIN
    SELECT gross_total, interchange_tot
      INTO v_gross, v_inter
      FROM settlement_batches
     WHERE batch_id = p_batch_id;

    SELECT COUNT(*), NVL(SUM(gross_amount), 0)
      INTO v_recount, v_regross
      FROM transactions
     WHERE batch_id = p_batch_id;

    IF ABS(v_regross - v_gross) > 0.01 THEN
      INSERT INTO exception_queue(exception_id, entity_type, entity_id, severity, code, detail, raised_at)
        VALUES (seq_exception_id.NEXTVAL, 'BATCH', p_batch_id, 'ERROR', 'BATCH_OUT_OF_BALANCE',
                'header ' || v_gross || ' vs lines ' || v_regross, SYSDATE);
      p_status := 'CLOSED_WITH_EXCEPTIONS';
    ELSE
      p_status := 'CLOSED';
    END IF;

    p_net_total := v_regross - v_inter;

    UPDATE settlement_batches
       SET status      = p_status,
           txn_count   = v_recount,
           gross_total = v_regross,
           net_total   = p_net_total,
           closed_at   = SYSDATE
     WHERE batch_id = p_batch_id;

    UPDATE transactions
       SET status = 'SETTLED'
     WHERE batch_id = p_batch_id;

    INSERT INTO audit_log(audit_id, entity_type, entity_id, action, detail, logged_at)
      VALUES (seq_audit_id.NEXTVAL, 'BATCH', p_batch_id, 'CLOSED',
              'net ' || p_net_total, SYSDATE);
  END close_batch;

  -- Re-open a closed batch and price it again — used when a rate correction
  -- lands after the fact. The table name is assembled at runtime because the
  -- archive lives in a date-suffixed table.
  PROCEDURE reprice_batch(
      p_batch_id IN  NUMBER,
      p_reason   IN  VARCHAR2,
      p_repriced OUT NUMBER
  ) IS
    v_sql     VARCHAR2(400);
    v_date    DATE;
    v_priced  NUMBER;
    v_inter   NUMBER;
  BEGIN
    SELECT business_date INTO v_date
      FROM settlement_batches
     WHERE batch_id = p_batch_id;

    UPDATE settlement_batches
       SET status = 'REPRICING'
     WHERE batch_id = p_batch_id;

    v_sql := 'UPDATE transactions SET status = ''BATCHED'' WHERE batch_id = :1';
    EXECUTE IMMEDIATE v_sql USING p_batch_id;

    price_interchange(p_batch_id, v_priced, v_inter);
    p_repriced := v_priced;

    INSERT INTO audit_log(audit_id, entity_type, entity_id, action, detail, logged_at)
      VALUES (seq_audit_id.NEXTVAL, 'BATCH', p_batch_id, 'REPRICED', p_reason, SYSDATE);
  END reprice_batch;

  -- One row per batch on a date, with what it settled.
  PROCEDURE batch_summary(
      p_business_date IN  DATE,
      p_cursor        OUT SYS_REFCURSOR
  ) IS
  BEGIN
    OPEN p_cursor FOR
      SELECT b.batch_id,
             b.business_date,
             b.status,
             b.txn_count,
             b.gross_total,
             b.interchange_tot,
             b.net_total,
             b.closed_at
        FROM settlement_batches b
       WHERE b.business_date = TRUNC(p_business_date)
       ORDER BY b.batch_id;
  END batch_summary;

  -- Anything still sitting unbatched past its date — the queue operations
  -- watch every morning.
  PROCEDURE unsettled_transactions(
      p_older_than IN  DATE,
      p_cursor     OUT SYS_REFCURSOR
  ) IS
  BEGIN
    OPEN p_cursor FOR
      SELECT t.txn_id,
             t.posted_at,
             t.gross_amount,
             t.currency,
             t.status,
             m.name AS merchant_name,
             c.pan_last4
        FROM transactions t
        JOIN merchants m ON m.merchant_id = t.merchant_id
        JOIN cards c ON c.card_id = t.card_id
       WHERE t.batch_id IS NULL
         AND t.posted_at < p_older_than
       ORDER BY t.posted_at;
  END unsettled_transactions;

END pkg_settlement;
/
