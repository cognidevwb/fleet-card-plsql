-- ─────────────────────────────────────────────────────────────
--  Fleet card platform — schema.
--
--  Card issuing and acceptance for a commercial fuel-card programme:
--  cardholders and their vehicles, merchant acceptance and MCC policy,
--  real-time authorization, nightly settlement, interchange, and
--  volume-tier rebates back to the customer.
-- ─────────────────────────────────────────────────────────────

CREATE TABLE customers (
  customer_id     NUMBER(12)    NOT NULL,
  name            VARCHAR2(160) NOT NULL,
  status          VARCHAR2(20)  DEFAULT 'ACTIVE',
  credit_limit    NUMBER(14,2)  DEFAULT 0,
  exposure        NUMBER(14,2)  DEFAULT 0,
  billing_cycle   VARCHAR2(20)  DEFAULT 'WEEKLY',
  rebate_plan_id  NUMBER(12),
  onboarded_at    DATE          DEFAULT SYSDATE,
  CONSTRAINT pk_customers PRIMARY KEY (customer_id)
);

CREATE TABLE cards (
  card_id         NUMBER(12)    NOT NULL,
  customer_id     NUMBER(12)    NOT NULL,
  pan_last4       VARCHAR2(4)   NOT NULL,
  status          VARCHAR2(20)  DEFAULT 'ACTIVE',
  issued_at       DATE          DEFAULT SYSDATE,
  expires_on      DATE,
  daily_limit     NUMBER(12,2)  DEFAULT 500,
  txn_limit       NUMBER(12,2)  DEFAULT 250,
  requires_odo    CHAR(1)       DEFAULT 'Y',
  requires_driver CHAR(1)       DEFAULT 'Y',
  CONSTRAINT pk_cards PRIMARY KEY (card_id)
);

CREATE TABLE vehicles (
  vehicle_id      NUMBER(12)    NOT NULL,
  customer_id     NUMBER(12)    NOT NULL,
  plate           VARCHAR2(20),
  tank_capacity   NUMBER(8,2)   DEFAULT 0,
  last_odometer   NUMBER(12)    DEFAULT 0,
  fuel_type       VARCHAR2(20)  DEFAULT 'DIESEL',
  CONSTRAINT pk_vehicles PRIMARY KEY (vehicle_id)
);

CREATE TABLE card_vehicle (
  card_id         NUMBER(12)    NOT NULL,
  vehicle_id      NUMBER(12)    NOT NULL,
  CONSTRAINT pk_card_vehicle PRIMARY KEY (card_id, vehicle_id)
);

CREATE TABLE merchants (
  merchant_id     NUMBER(12)    NOT NULL,
  name            VARCHAR2(160) NOT NULL,
  mcc             VARCHAR2(4)   NOT NULL,
  network         VARCHAR2(20)  DEFAULT 'PROPRIETARY',
  country         VARCHAR2(2)   DEFAULT 'US',
  settlement_ccy  VARCHAR2(3)   DEFAULT 'USD',
  in_network      CHAR(1)       DEFAULT 'Y',
  CONSTRAINT pk_merchants PRIMARY KEY (merchant_id)
);

-- Per-customer acceptance policy: which MCCs are allowed, and the product
-- restrictions that ride with them.
CREATE TABLE mcc_policy (
  policy_id       NUMBER(12)    NOT NULL,
  customer_id     NUMBER(12)    NOT NULL,
  mcc             VARCHAR2(4)   NOT NULL,
  allowed         CHAR(1)       DEFAULT 'Y',
  max_amount      NUMBER(12,2),
  CONSTRAINT pk_mcc_policy PRIMARY KEY (policy_id)
);

-- Rolling velocity counters, maintained by the authorization path.
CREATE TABLE velocity_counters (
  card_id         NUMBER(12)    NOT NULL,
  window_start    DATE          NOT NULL,
  txn_count       NUMBER(8)     DEFAULT 0,
  amount_total    NUMBER(14,2)  DEFAULT 0,
  gallons_total   NUMBER(12,3)  DEFAULT 0,
  CONSTRAINT pk_velocity PRIMARY KEY (card_id, window_start)
);

CREATE TABLE auth_requests (
  auth_id         NUMBER(12)    NOT NULL,
  card_id         NUMBER(12)    NOT NULL,
  merchant_id     NUMBER(12)    NOT NULL,
  requested_at    DATE          DEFAULT SYSDATE,
  amount          NUMBER(12,2)  NOT NULL,
  gallons         NUMBER(12,3),
  odometer        NUMBER(12),
  driver_id       VARCHAR2(20),
  product_code    VARCHAR2(10),
  decision        VARCHAR2(20),
  decline_reason  VARCHAR2(60),
  hold_amount     NUMBER(12,2)  DEFAULT 0,
  CONSTRAINT pk_auth_requests PRIMARY KEY (auth_id)
);

CREATE TABLE transactions (
  txn_id          NUMBER(12)    NOT NULL,
  auth_id         NUMBER(12),
  card_id         NUMBER(12)    NOT NULL,
  merchant_id     NUMBER(12)    NOT NULL,
  posted_at       DATE          DEFAULT SYSDATE,
  gross_amount    NUMBER(12,2)  DEFAULT 0,
  fuel_amount     NUMBER(12,2)  DEFAULT 0,
  tax_amount      NUMBER(12,2)  DEFAULT 0,
  gallons         NUMBER(12,3)  DEFAULT 0,
  currency        VARCHAR2(3)   DEFAULT 'USD',
  status          VARCHAR2(20)  DEFAULT 'POSTED',
  batch_id        NUMBER(12),
  CONSTRAINT pk_transactions PRIMARY KEY (txn_id)
);

CREATE TABLE settlement_batches (
  batch_id        NUMBER(12)    NOT NULL,
  business_date   DATE          NOT NULL,
  status          VARCHAR2(20)  DEFAULT 'OPEN',
  txn_count       NUMBER(10)    DEFAULT 0,
  gross_total     NUMBER(16,2)  DEFAULT 0,
  interchange_tot NUMBER(16,2)  DEFAULT 0,
  net_total       NUMBER(16,2)  DEFAULT 0,
  closed_at       DATE,
  CONSTRAINT pk_settlement_batches PRIMARY KEY (batch_id)
);

CREATE TABLE interchange_rates (
  rate_id         NUMBER(12)    NOT NULL,
  network         VARCHAR2(20)  NOT NULL,
  mcc             VARCHAR2(4),
  basis_points    NUMBER(8,4)   DEFAULT 0,
  per_txn_fee     NUMBER(8,4)   DEFAULT 0,
  effective_from  DATE          NOT NULL,
  effective_to    DATE,
  CONSTRAINT pk_interchange_rates PRIMARY KEY (rate_id)
);

CREATE TABLE rebate_plans (
  rebate_plan_id  NUMBER(12)    NOT NULL,
  name            VARCHAR2(80)  NOT NULL,
  basis           VARCHAR2(20)  DEFAULT 'GALLONS',
  CONSTRAINT pk_rebate_plans PRIMARY KEY (rebate_plan_id)
);

CREATE TABLE rebate_tiers (
  tier_id         NUMBER(12)    NOT NULL,
  rebate_plan_id  NUMBER(12)    NOT NULL,
  from_volume     NUMBER(14,3)  DEFAULT 0,
  to_volume       NUMBER(14,3),
  rate_per_unit   NUMBER(10,5)  DEFAULT 0,
  CONSTRAINT pk_rebate_tiers PRIMARY KEY (tier_id)
);

CREATE TABLE rebate_accruals (
  accrual_id      NUMBER(12)    NOT NULL,
  customer_id     NUMBER(12)    NOT NULL,
  period_start    DATE          NOT NULL,
  period_end      DATE          NOT NULL,
  volume          NUMBER(14,3)  DEFAULT 0,
  amount          NUMBER(14,2)  DEFAULT 0,
  status          VARCHAR2(20)  DEFAULT 'ACCRUED',
  CONSTRAINT pk_rebate_accruals PRIMARY KEY (accrual_id)
);

CREATE TABLE fx_rates (
  from_ccy        VARCHAR2(3)   NOT NULL,
  to_ccy          VARCHAR2(3)   NOT NULL,
  rate_date       DATE          NOT NULL,
  mid_rate        NUMBER(18,8)  NOT NULL,
  spread_bps      NUMBER(8,4)   DEFAULT 0,
  CONSTRAINT pk_fx_rates PRIMARY KEY (from_ccy, to_ccy, rate_date)
);

CREATE TABLE invoices (
  invoice_id      NUMBER(12)    NOT NULL,
  customer_id     NUMBER(12)    NOT NULL,
  period_start    DATE          NOT NULL,
  period_end      DATE          NOT NULL,
  fuel_total      NUMBER(14,2)  DEFAULT 0,
  tax_total       NUMBER(14,2)  DEFAULT 0,
  fee_total       NUMBER(14,2)  DEFAULT 0,
  rebate_total    NUMBER(14,2)  DEFAULT 0,
  amount_due      NUMBER(14,2)  DEFAULT 0,
  currency        VARCHAR2(3)   DEFAULT 'USD',
  status          VARCHAR2(20)  DEFAULT 'DRAFT',
  CONSTRAINT pk_invoices PRIMARY KEY (invoice_id)
);

CREATE TABLE exception_queue (
  exception_id    NUMBER(12)    NOT NULL,
  entity_type     VARCHAR2(30)  NOT NULL,
  entity_id       NUMBER(12)    NOT NULL,
  severity        VARCHAR2(10)  DEFAULT 'WARN',
  code            VARCHAR2(40)  NOT NULL,
  detail          VARCHAR2(400),
  raised_at       DATE          DEFAULT SYSDATE,
  CONSTRAINT pk_exception_queue PRIMARY KEY (exception_id)
);

CREATE TABLE audit_log (
  audit_id        NUMBER(12)    NOT NULL,
  entity_type     VARCHAR2(30)  NOT NULL,
  entity_id       NUMBER(12)    NOT NULL,
  action          VARCHAR2(40)  NOT NULL,
  detail          VARCHAR2(400),
  logged_at       DATE          DEFAULT SYSDATE,
  CONSTRAINT pk_audit_log PRIMARY KEY (audit_id)
);

CREATE SEQUENCE seq_auth_id      START WITH 100000 INCREMENT BY 1;
CREATE SEQUENCE seq_txn_id       START WITH 100000 INCREMENT BY 1;
CREATE SEQUENCE seq_batch_id     START WITH 1000 INCREMENT BY 1;
CREATE SEQUENCE seq_accrual_id   START WITH 1000 INCREMENT BY 1;
CREATE SEQUENCE seq_invoice_id   START WITH 1000 INCREMENT BY 1;
CREATE SEQUENCE seq_exception_id START WITH 1000 INCREMENT BY 1;
CREATE SEQUENCE seq_audit_id     START WITH 1000 INCREMENT BY 1;

CREATE INDEX ix_txn_batch     ON transactions (batch_id);
CREATE INDEX ix_txn_card      ON transactions (card_id, posted_at);
CREATE INDEX ix_auth_card     ON auth_requests (card_id, requested_at);
CREATE INDEX ix_mcc_customer  ON mcc_policy (customer_id, mcc);
CREATE INDEX ix_tiers_plan    ON rebate_tiers (rebate_plan_id, from_volume);
