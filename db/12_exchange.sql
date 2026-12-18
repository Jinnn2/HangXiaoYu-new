-- 航小鱼：交易所（现货与期货共用的撮合引擎）存储过程与视图；期货特有的保证金、盯市、交割见 13_futures.sql
--
-- 撮合规则：价格优先、时间优先；成交价取被动方（maker）挂单价；同一用户的买卖单不互相成交（撤掉被动方的旧单）。
-- 并发控制：同一合约的下单、撤单用事务级咨询锁 pg_advisory_xact_lock(7101, 合约编号) 串行化，
--           不同合约互不阻塞。锁随事务提交或回滚自动释放。
-- 资金流（现货）：
--   买单挂出   用户 → 交易所冻结   数量 × 限价            SPOT_HOLD（引用挂单）
--   成交       交易所冻结 → 托管   成交数量 × 成交价      SPOT_PAYMENT（引用新生成的现货订单）
--              成交价低于限价时    交易所冻结 → 用户       SPOT_RELEASE（价格改善的差额）
--   撤单       交易所冻结 → 用户   剩余数量 × 限价         SPOT_RELEASE
--   卖单不冻结积分（设计决策 D9）：卖方违约走已有的"交付超时 → 核实 → 退款 + 信誉 −10"。
-- 每笔现货成交生成一件"现货商品"和一张已付款的订单（origin = 'SPOT'），之后与一口价订单相同地交付、收货、结算。
-- 期货成交只改变双方持仓（ex_position），积分以保证金形式占用（MARGIN_IN / MARGIN_OUT），到期才交割实物。

CREATE OR REPLACE FUNCTION hxy.ex_lock_class() RETURNS INTEGER
LANGUAGE sql IMMUTABLE AS $$ SELECT 7101 $$;

-- 涨跌停价：以上一结算价为基准 ±limit_pct%，按最小变动价位取整（跌停向上取整、涨停向下取整）。
CREATE OR REPLACE FUNCTION hxy.ex_price_band(p_contract_id INTEGER, OUT limit_down BIGINT, OUT limit_up BIGINT, OUT tick BIGINT)
LANGUAGE sql STABLE AS $$
    SELECT GREATEST(p.tick_size, ceil(c.prev_settle_price * (100 - p.limit_pct) / 100.0 / p.tick_size)::BIGINT * p.tick_size),
           GREATEST(p.tick_size, floor(c.prev_settle_price * (100 + p.limit_pct) / 100.0 / p.tick_size)::BIGINT * p.tick_size),
           p.tick_size
      FROM hxy.ex_contract c JOIN hxy.ex_product p ON p.product_id = c.product_id
     WHERE c.contract_id = p_contract_id;
$$;

-- =====================================================================
-- 管理员：新增品种、上市现货合约
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_create_product(
    p_admin_id BIGINT, p_code TEXT, p_name TEXT, p_category_id INTEGER, p_unit_desc TEXT,
    p_condition SMALLINT DEFAULT 4, p_description TEXT DEFAULT '', p_tick BIGINT DEFAULT 1, p_limit_pct SMALLINT DEFAULT 10,
    p_keywords TEXT[] DEFAULT '{}'
) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    v_id INTEGER;
BEGIN
    PERFORM hxy.assert_admin(p_admin_id);
    INSERT INTO hxy.ex_product (code, name, category_id, unit_desc, condition_level, description, tick_size, limit_pct)
    VALUES (upper(btrim(p_code)), btrim(p_name), p_category_id, btrim(p_unit_desc), p_condition,
            COALESCE(p_description, ''), p_tick, p_limit_pct)
    RETURNING product_id INTO v_id;
    INSERT INTO hxy.ex_product_keyword (product_id, keyword)
    SELECT DISTINCT v_id, btrim(k) FROM unnest(COALESCE(p_keywords, '{}')) AS k;
    RETURN v_id;
END $$;

-- 上市现货合约：合约代码 = 品种代码；p_ref_price 为首个周期的参考价（涨跌停基准）。
CREATE OR REPLACE FUNCTION hxy.ex_list_spot(
    p_admin_id BIGINT, p_product_id INTEGER, p_ref_price BIGINT, p_settle_interval INTERVAL DEFAULT INTERVAL '1 day'
) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    v_id INTEGER;
    v_code TEXT;
BEGIN
    PERFORM hxy.assert_admin(p_admin_id);
    SELECT code INTO v_code FROM hxy.ex_product WHERE product_id = p_product_id AND status = 'ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION '品种 % 不存在或已停用', p_product_id; END IF;
    IF EXISTS (SELECT 1 FROM hxy.ex_contract WHERE product_id = p_product_id AND kind = 'SPOT') THEN
        RAISE EXCEPTION '品种 % 已有现货合约', v_code;
    END IF;
    INSERT INTO hxy.ex_contract (product_id, kind, symbol, settle_interval, next_settle_at, prev_settle_price)
    VALUES (p_product_id, 'SPOT', v_code, p_settle_interval,
            date_bin(p_settle_interval, clock_timestamp(), TIMESTAMPTZ '2000-01-01 00:00:00+08') + p_settle_interval,
            p_ref_price)
    RETURNING contract_id INTO v_id;
    RETURN v_id;
END $$;

-- 管理员暂停 / 恢复交易。暂停时盘口保留，不能下单（可以撤单）。
CREATE OR REPLACE FUNCTION hxy.ex_set_contract_status(p_admin_id BIGINT, p_contract_id INTEGER, p_status TEXT)
RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM hxy.assert_admin(p_admin_id);
    IF p_status NOT IN ('TRADING', 'HALTED') THEN RAISE EXCEPTION '只能设为 TRADING 或 HALTED'; END IF;
    PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), p_contract_id);
    UPDATE hxy.ex_contract SET status = p_status WHERE contract_id = p_contract_id AND status IN ('TRADING', 'HALTED');
    IF NOT FOUND THEN RAISE EXCEPTION '合约 % 不存在或已结束', p_contract_id; END IF;
END $$;

-- =====================================================================
-- 撤单（调用方须已持有该合约的咨询锁）：剩余部分作废，买单退回剩余冻结
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_cancel_locked(p_ex_order_id BIGINT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    o      hxy.ex_order%ROWTYPE;
    v_kind TEXT;
    v_user BIGINT;
    v_hold BIGINT := hxy.account_of('PLATFORM_EXCHANGE_HOLD');
BEGIN
    SELECT * INTO o FROM hxy.ex_order WHERE ex_order_id = p_ex_order_id FOR UPDATE;
    IF o.status NOT IN ('NEW', 'PARTIAL') THEN
        RAISE EXCEPTION '挂单 % 已结束，不能撤销', p_ex_order_id;
    END IF;
    UPDATE hxy.ex_order SET status = 'CANCELED' WHERE ex_order_id = p_ex_order_id;
    SELECT kind INTO v_kind FROM hxy.ex_contract WHERE contract_id = o.contract_id;
    IF v_kind = 'SPOT' AND o.side = 'BUY' THEN
        v_user := hxy.account_of('USER', o.user_id);
        PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_user, v_hold) ORDER BY account_id FOR UPDATE;
        PERFORM hxy.post_transfer('SPOT_RELEASE', v_hold, v_user, (o.qty - o.filled_qty)::BIGINT * o.price,
                                  p_ex_order_id => p_ex_order_id);
    ELSIF v_kind = 'FUTURES' THEN  -- 期货撤单后挂单保证金不再占用，超出部分退回可用
        PERFORM hxy.ex_margin_sync(o.user_id, 'RELEASE');
    END IF;
END $$;

CREATE OR REPLACE FUNCTION hxy.ex_cancel_order(p_ex_order_id BIGINT, p_user_id BIGINT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    o hxy.ex_order%ROWTYPE;
BEGIN
    SELECT * INTO o FROM hxy.ex_order WHERE ex_order_id = p_ex_order_id;
    IF NOT FOUND THEN RAISE EXCEPTION '挂单 % 不存在', p_ex_order_id; END IF;
    IF o.user_id <> p_user_id THEN RAISE EXCEPTION '只能撤销自己的挂单'; END IF;
    PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), o.contract_id);
    PERFORM hxy.ex_cancel_locked(p_ex_order_id);
END $$;

-- 撤销某用户的全部有效挂单（封禁用户时调用）。返回撤销数量。
CREATE OR REPLACE FUNCTION hxy.ex_cancel_user_orders(p_user_id BIGINT) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    r RECORD;
    v_count INTEGER := 0;
BEGIN
    FOR r IN SELECT ex_order_id, contract_id FROM hxy.ex_order
              WHERE user_id = p_user_id AND status IN ('NEW', 'PARTIAL')
              ORDER BY contract_id, ex_order_id
    LOOP
        PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), r.contract_id);
        PERFORM hxy.ex_cancel_locked(r.ex_order_id);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END $$;

-- =====================================================================
-- 现货成交（调用方须已持有咨询锁并锁定双方挂单）：更新挂单、生成现货商品与订单、划转积分、写成交
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_spot_fill(
    p_buy_id BIGINT, p_sell_id BIGINT, p_price BIGINT, p_qty INTEGER, p_taker_side TEXT
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    b         hxy.ex_order%ROWTYPE;
    s         hxy.ex_order%ROWTYPE;
    prod      hxy.ex_product%ROWTYPE;
    v_symbol  TEXT;
    v_now     TIMESTAMPTZ := clock_timestamp();
    v_amount  BIGINT := p_price * p_qty;
    v_buyer   BIGINT;
    v_hold    BIGINT := hxy.account_of('PLATFORM_EXCHANGE_HOLD');
    v_escrow  BIGINT := hxy.account_of('PLATFORM_ESCROW');
    v_listing BIGINT;
    v_order   BIGINT;
    v_trade   BIGINT;
BEGIN
    SELECT * INTO b FROM hxy.ex_order WHERE ex_order_id = p_buy_id;
    SELECT * INTO s FROM hxy.ex_order WHERE ex_order_id = p_sell_id;
    SELECT symbol INTO v_symbol FROM hxy.ex_contract WHERE contract_id = b.contract_id;
    SELECT p.* INTO prod FROM hxy.ex_product p
     WHERE p.product_id = (SELECT product_id FROM hxy.ex_contract WHERE contract_id = b.contract_id);

    UPDATE hxy.ex_order
       SET filled_qty = filled_qty + p_qty,
           status = CASE WHEN filled_qty + p_qty = qty THEN 'FILLED' ELSE 'PARTIAL' END
     WHERE ex_order_id IN (p_buy_id, p_sell_id);

    -- 实物履约：卖方名下生成一件"现货商品"（禁止再售，不会回到二手市场），买方得到一张已付款订单
    INSERT INTO hxy.listing (seller_id, category_id, title, description, condition_level,
                             current_price_points, status, relist_blocked)
    VALUES (s.user_id, prod.category_id, format('%s × %s', prod.name, p_qty),
            format('交易所现货成交：%s，成交价 %s 积分 / %s，数量 %s。%s', v_symbol, p_price, prod.unit_desc, p_qty, prod.description),
            prod.condition_level, v_amount, 'TRADING', TRUE)
    RETURNING listing_id INTO v_listing;
    INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at, paid_at)
    VALUES (v_listing, b.user_id, v_amount, 'PENDING_DELIVERY', 'SPOT', v_now, v_now)
    RETURNING order_id INTO v_order;

    v_buyer := hxy.account_of('USER', b.user_id);
    PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_buyer, v_hold, v_escrow)
     ORDER BY account_id FOR UPDATE;
    PERFORM hxy.post_transfer('SPOT_PAYMENT', v_hold, v_escrow, v_amount, p_order_id => v_order);
    IF b.price > p_price THEN  -- 价格改善：按限价冻结、按更低的成交价付款，差额退回
        PERFORM hxy.post_transfer('SPOT_RELEASE', v_hold, v_buyer, (b.price - p_price) * p_qty,
                                  p_ex_order_id => p_buy_id);
    END IF;

    INSERT INTO hxy.ex_trade (contract_id, buy_order_id, sell_order_id, price, qty, taker_side, executed_at, order_id)
    VALUES (b.contract_id, p_buy_id, p_sell_id, p_price, p_qty, p_taker_side, v_now, v_order)
    RETURNING ex_trade_id INTO v_trade;
    RETURN v_trade;
END $$;

-- =====================================================================
-- 下单并撮合
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_place_order(
    p_contract_id INTEGER,
    p_user_id     BIGINT,
    p_side        TEXT,
    p_type        TEXT,
    p_price       BIGINT,
    p_qty         INTEGER,
    p_source      TEXT DEFAULT 'USER'
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    c          hxy.ex_contract%ROWTYPE;
    band       RECORD;
    v_price    BIGINT;
    v_id       BIGINT;
    v_left     INTEGER;
    v_fill     INTEGER;
    m          hxy.ex_order%ROWTYPE;
    v_user     BIGINT;
    v_hold     BIGINT := hxy.account_of('PLATFORM_EXCHANGE_HOLD');
    v_balance  BIGINT;
    v_need_before BIGINT;
BEGIN
    IF p_side IS NULL OR p_side NOT IN ('BUY', 'SELL') THEN RAISE EXCEPTION '方向只能是 BUY 或 SELL'; END IF;
    IF p_type IS NULL OR p_type NOT IN ('LIMIT', 'MARKET') THEN RAISE EXCEPTION '委托类型只能是 LIMIT 或 MARKET'; END IF;
    IF p_qty IS NULL OR p_qty < 1 OR p_qty > 1000 THEN RAISE EXCEPTION '数量必须在 1 到 1000 之间'; END IF;

    -- 1. 同一合约的撮合串行化：拿到锁之后再读盘口
    PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), p_contract_id);
    SELECT * INTO c FROM hxy.ex_contract WHERE contract_id = p_contract_id;
    IF NOT FOUND THEN RAISE EXCEPTION '合约 % 不存在', p_contract_id; END IF;
    IF c.status <> 'TRADING' THEN RAISE EXCEPTION '合约 % 当前不可交易', c.symbol; END IF;
    IF c.kind = 'FUTURES' AND clock_timestamp() >= c.last_trade_at THEN
        RAISE EXCEPTION '合约 % 已过最后交易时间', c.symbol;
    END IF;
    IF p_source <> 'LIQUIDATION' THEN  -- 强平单由系统代被封禁或保证金不足的用户下达
        PERFORM hxy.assert_active_user(p_user_id);
    END IF;

    -- 2. 价格：限价须在涨跌停内且是最小变动价位的整数倍；市价单以涨停 / 跌停价为保护价
    band := hxy.ex_price_band(p_contract_id);
    IF p_type = 'LIMIT' THEN
        IF p_price IS NULL OR p_price % band.tick <> 0 THEN
            RAISE EXCEPTION '限价必须是 % 的整数倍', band.tick;
        END IF;
        IF p_price < band.limit_down OR p_price > band.limit_up THEN
            RAISE EXCEPTION '价格超出涨跌停范围 [%, %]', band.limit_down, band.limit_up;
        END IF;
        v_price := p_price;
    ELSE
        v_price := CASE p_side WHEN 'BUY' THEN band.limit_up ELSE band.limit_down END;
    END IF;

    IF c.kind = 'FUTURES' THEN
        v_need_before := hxy.ex_margin_need(p_user_id);
    END IF;

    INSERT INTO hxy.ex_order (contract_id, user_id, side, order_type, price, qty, source)
    VALUES (p_contract_id, p_user_id, p_side, p_type, v_price, p_qty, p_source)
    RETURNING ex_order_id INTO v_id;

    -- 3. 现货买单冻结 数量 × 限价；期货按"全部挂单成交后的最坏持仓"计算保证金，
    --    占用增加时须先补足（可用积分不足则拒绝），减仓单不需要追加保证金
    IF c.kind = 'FUTURES' THEN
        IF hxy.ex_margin_need(p_user_id) > v_need_before THEN
            PERFORM hxy.ex_margin_sync(p_user_id, 'REQUIRE');
        END IF;
    ELSIF p_side = 'BUY' THEN
        v_user := hxy.account_of('USER', p_user_id);
        PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_user, v_hold) ORDER BY account_id FOR UPDATE;
        SELECT balance_points INTO v_balance FROM hxy.point_account WHERE account_id = v_user;
        IF v_balance < v_price * p_qty THEN
            RAISE EXCEPTION '积分不足：可用 %，需要冻结 %', v_balance, v_price * p_qty;
        END IF;
        PERFORM hxy.post_transfer('SPOT_HOLD', v_user, v_hold, v_price * p_qty, p_ex_order_id => v_id);
    END IF;

    -- 4. 撮合：沿部分索引 ex_book_ask / ex_book_bid 取最优对手，价格优先、时间优先
    v_left := p_qty;
    LOOP
        EXIT WHEN v_left = 0;
        IF p_side = 'BUY' THEN
            SELECT * INTO m FROM hxy.ex_order
             WHERE contract_id = p_contract_id AND side = 'SELL' AND status IN ('NEW', 'PARTIAL') AND price <= v_price
             ORDER BY price ASC, ex_order_id ASC LIMIT 1 FOR UPDATE;
        ELSE
            SELECT * INTO m FROM hxy.ex_order
             WHERE contract_id = p_contract_id AND side = 'BUY' AND status IN ('NEW', 'PARTIAL') AND price >= v_price
             ORDER BY price DESC, ex_order_id ASC LIMIT 1 FOR UPDATE;
        END IF;
        EXIT WHEN NOT FOUND;
        IF m.user_id = p_user_id THEN  -- 防自成交：撤掉自己在对手盘上的旧单，继续向下一档撮合
            PERFORM hxy.ex_cancel_locked(m.ex_order_id);
            CONTINUE;
        END IF;
        v_fill := LEAST(v_left, m.qty - m.filled_qty);
        IF c.kind = 'FUTURES' THEN
            IF p_side = 'BUY' THEN
                PERFORM hxy.ex_futures_fill(v_id, m.ex_order_id, m.price, v_fill, 'BUY');
            ELSE
                PERFORM hxy.ex_futures_fill(m.ex_order_id, v_id, m.price, v_fill, 'SELL');
            END IF;
        ELSIF p_side = 'BUY' THEN
            PERFORM hxy.ex_spot_fill(v_id, m.ex_order_id, m.price, v_fill, 'BUY');
        ELSE
            PERFORM hxy.ex_spot_fill(m.ex_order_id, v_id, m.price, v_fill, 'SELL');
        END IF;
        v_left := v_left - v_fill;
    END LOOP;

    -- 5. 市价单（IOC）未成交部分立即撤销；限价单剩余部分留在盘口
    IF v_left > 0 AND p_type = 'MARKET' THEN
        PERFORM hxy.ex_cancel_locked(v_id);
    ELSIF c.kind = 'FUTURES' THEN  -- 减仓成交后占用下降，超出部分退回可用
        PERFORM hxy.ex_margin_sync(p_user_id, 'RELEASE');
    END IF;
    RETURN v_id;
END $$;

-- =====================================================================
-- 结算周期滚动（定时任务）：记录结算价，作为下一周期涨跌停的基准
--   现货：结算价 = 周期内最后一笔成交价（收盘价）
--   期货：结算价 = 周期内成交量加权均价（无成交沿用上次），随后按结算价盯市划转、追加保证金、强平
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_roll_settlements(p_limit INTEGER DEFAULT 100) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    c       RECORD;
    v_next  TIMESTAMPTZ;
    v_price BIGINT;
    v_vol   INTEGER;
    v_count INTEGER := 0;
    v_now   TIMESTAMPTZ := clock_timestamp();
    v_sid   BIGINT;
BEGIN
    FOR c IN SELECT * FROM hxy.ex_contract
              WHERE status IN ('TRADING', 'HALTED') AND next_settle_at <= v_now
                AND (kind = 'SPOT' OR next_settle_at <= last_trade_at)
              ORDER BY contract_id FOR UPDATE SKIP LOCKED LIMIT p_limit
    LOOP
        PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), c.contract_id);
        v_next := c.next_settle_at;
        v_price := c.prev_settle_price;
        -- 停机期间错过的周期逐个补记（期货盈亏可以只按最终结算价划转一次：各周期的差价逐项相消）
        WHILE v_next <= v_now AND (c.kind = 'SPOT' OR v_next <= c.last_trade_at) LOOP
            SELECT COALESCE(SUM(qty), 0) INTO v_vol FROM hxy.ex_trade
             WHERE contract_id = c.contract_id AND executed_at >= v_next - c.settle_interval AND executed_at < v_next;
            IF c.kind = 'SPOT' THEN
                SELECT COALESCE((SELECT price FROM hxy.ex_trade
                                  WHERE contract_id = c.contract_id AND executed_at < v_next
                                  ORDER BY executed_at DESC, ex_trade_id DESC LIMIT 1), v_price)
                  INTO v_price;
            ELSE
                v_price := hxy.ex_vwap(c.contract_id, v_next - c.settle_interval, v_next, v_price);
            END IF;
            INSERT INTO hxy.ex_settlement (contract_id, price, volume, settled_at)
            VALUES (c.contract_id, v_price, v_vol, v_next)
            RETURNING settlement_id INTO v_sid;
            v_next := v_next + c.settle_interval;
        END LOOP;
        UPDATE hxy.ex_contract SET prev_settle_price = v_price, next_settle_at = v_next
         WHERE contract_id = c.contract_id;
        IF c.kind = 'FUTURES' THEN
            PERFORM hxy.ex_settle_futures(c.contract_id, v_sid, TRUE);
        END IF;
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END $$;

-- =====================================================================
-- 视图与查询函数
-- =====================================================================

-- 合约行情：最新价、涨跌（相对上一结算价）、24 小时高低量额、买一卖一；期货另有持仓量（多头持仓合计）与保证金比例。
CREATE OR REPLACE VIEW hxy.v_ex_ticker AS
SELECT c.contract_id, c.symbol, c.kind, c.status, c.delivery_at, c.last_trade_at,
       c.prev_settle_price, c.next_settle_at, c.settle_interval,
       p.product_id, p.code AS product_code, p.name AS product_name, p.unit_desc, p.tick_size, p.limit_pct,
       p.category_id, cat.name AS category_name, p.description, p.initial_margin_pct, p.maint_margin_pct,
       (SELECT COALESCE(SUM(net_qty), 0) FROM hxy.ex_position x WHERE x.contract_id = c.contract_id AND x.net_qty > 0)
           AS open_interest,
       band.limit_down, band.limit_up,
       COALESCE(last.price, c.prev_settle_price) AS last_price,
       last.executed_at AS last_trade_time,
       COALESCE(last.price, c.prev_settle_price) - c.prev_settle_price AS change_points,
       round((COALESCE(last.price, c.prev_settle_price) - c.prev_settle_price) * 100.0 / c.prev_settle_price, 2) AS change_pct,
       d.high_24h, d.low_24h, COALESCE(d.volume_24h, 0) AS volume_24h, COALESCE(d.turnover_24h, 0) AS turnover_24h,
       COALESCE(d.trades_24h, 0) AS trades_24h,
       (SELECT max(price) FROM hxy.ex_order o WHERE o.contract_id = c.contract_id AND o.side = 'BUY'
           AND o.status IN ('NEW', 'PARTIAL')) AS best_bid,
       (SELECT min(price) FROM hxy.ex_order o WHERE o.contract_id = c.contract_id AND o.side = 'SELL'
           AND o.status IN ('NEW', 'PARTIAL')) AS best_ask
  FROM hxy.ex_contract c
  JOIN hxy.ex_product p ON p.product_id = c.product_id
  JOIN hxy.category cat ON cat.category_id = p.category_id
  CROSS JOIN LATERAL hxy.ex_price_band(c.contract_id) band
  LEFT JOIN LATERAL (SELECT t.price, t.executed_at FROM hxy.ex_trade t WHERE t.contract_id = c.contract_id
                      ORDER BY t.executed_at DESC, t.ex_trade_id DESC LIMIT 1) last ON TRUE
  LEFT JOIN LATERAL (SELECT max(t.price) AS high_24h, min(t.price) AS low_24h, SUM(t.qty) AS volume_24h,
                            SUM(t.qty::BIGINT * t.price) AS turnover_24h, COUNT(*) AS trades_24h
                       FROM hxy.ex_trade t
                      WHERE t.contract_id = c.contract_id
                        AND t.executed_at >= clock_timestamp() - INTERVAL '24 hours') d ON TRUE;

-- 盘口：按价位聚合的有效挂单剩余量。
CREATE OR REPLACE VIEW hxy.v_ex_book AS
SELECT contract_id, side, price, SUM(qty - filled_qty)::INTEGER AS qty, COUNT(*)::INTEGER AS orders
  FROM hxy.ex_order
 WHERE status IN ('NEW', 'PARTIAL')
 GROUP BY contract_id, side, price;

-- 我的委托：剩余量、成交均价。
CREATE OR REPLACE VIEW hxy.v_ex_orders AS
SELECT o.ex_order_id, o.contract_id, c.symbol, p.name AS product_name, o.user_id, o.side, o.order_type,
       o.price, o.qty, o.filled_qty, o.qty - o.filled_qty AS remaining_qty, o.status, o.source,
       o.created_at, o.updated_at,
       (SELECT round(SUM(t.price * t.qty)::NUMERIC / SUM(t.qty), 2) FROM hxy.ex_trade t
         WHERE t.buy_order_id = o.ex_order_id OR t.sell_order_id = o.ex_order_id) AS avg_fill_price
  FROM hxy.ex_order o
  JOIN hxy.ex_contract c ON c.contract_id = o.contract_id
  JOIN hxy.ex_product p ON p.product_id = c.product_id;

-- 逐笔成交（公开行情，不含双方身份）。
CREATE OR REPLACE VIEW hxy.v_ex_trades AS
SELECT t.ex_trade_id, t.contract_id, c.symbol, t.price, t.qty, t.taker_side, t.executed_at
  FROM hxy.ex_trade t JOIN hxy.ex_contract c ON c.contract_id = t.contract_id;

-- 挂单成交量审计：filled_qty 必须等于该挂单参与的全部成交数量之和（冗余列的一致性校验）。
CREATE OR REPLACE VIEW hxy.v_ex_order_audit AS
SELECT o.ex_order_id, o.filled_qty,
       COALESCE((SELECT SUM(t.qty) FROM hxy.ex_trade t
                  WHERE t.buy_order_id = o.ex_order_id OR t.sell_order_id = o.ex_order_id), 0) AS traded_qty
  FROM hxy.ex_order o;

-- K 线：把成交按时间桶聚合为开高低收与成交量。date_bin 以固定原点切桶，桶边界与时区无关。
CREATE OR REPLACE FUNCTION hxy.ex_candles(p_contract_id INTEGER, p_bucket INTERVAL, p_limit INTEGER DEFAULT 300)
RETURNS TABLE (bucket TIMESTAMPTZ, open BIGINT, high BIGINT, low BIGINT, close BIGINT, volume BIGINT)
LANGUAGE sql STABLE AS $$
    SELECT * FROM (
        SELECT date_bin(p_bucket, t.executed_at, TIMESTAMPTZ '2000-01-01 00:00:00+08') AS bucket,
               (array_agg(t.price ORDER BY t.executed_at, t.ex_trade_id))[1] AS open,
               max(t.price) AS high, min(t.price) AS low,
               (array_agg(t.price ORDER BY t.executed_at DESC, t.ex_trade_id DESC))[1] AS close,
               SUM(t.qty)::BIGINT AS volume
          FROM hxy.ex_trade t
         WHERE t.contract_id = p_contract_id
         GROUP BY 1
         ORDER BY 1 DESC
         LIMIT p_limit
    ) x ORDER BY bucket;
$$;

-- =====================================================================
-- 市场 ⇄ 交易所的"桥"：同一类东西在另一个模块的价格
-- =====================================================================

-- 每件商品匹配到的交易所品种（同分类且标题含品种关键词；多个命中取关键词最长者），
-- 附该品种现货的最新价与最近交割的期货合约最新价。
CREATE OR REPLACE VIEW hxy.v_listing_ex_ref AS
SELECT DISTINCT ON (l.listing_id)
       l.listing_id, p.product_id, p.code AS product_code, p.name AS product_name,
       s.symbol AS spot_symbol, s.last_price AS spot_price,
       f.symbol AS futures_symbol, f.last_price AS futures_price, f.delivery_at AS futures_delivery_at
  FROM hxy.listing l
  JOIN hxy.ex_product p ON p.category_id = l.category_id AND p.status = 'ACTIVE'
  JOIN hxy.ex_product_keyword k ON k.product_id = p.product_id AND strpos(l.title, k.keyword) > 0
  LEFT JOIN hxy.v_ex_ticker s ON s.product_id = p.product_id AND s.kind = 'SPOT'
  LEFT JOIN LATERAL (SELECT t.symbol, t.last_price, t.delivery_at FROM hxy.v_ex_ticker t
                      WHERE t.product_id = p.product_id AND t.kind = 'FUTURES' AND t.status = 'TRADING'
                      ORDER BY t.delivery_at LIMIT 1) f ON TRUE
 ORDER BY l.listing_id, char_length(k.keyword) DESC, p.product_id;

-- 每个品种在二手市场的在售情况：件数、最低价、最低价那件商品。
CREATE OR REPLACE VIEW hxy.v_ex_product_market AS
SELECT r.product_id, COUNT(*)::INTEGER AS on_sale_count,
       MIN(l.current_price_points) AS min_price,
       (array_agg(l.listing_id ORDER BY l.current_price_points, l.listing_id))[1] AS cheapest_listing_id
  FROM hxy.v_listing_ex_ref r
  JOIN hxy.listing l ON l.listing_id = r.listing_id
 WHERE l.status = 'ON_SALE'
 GROUP BY r.product_id;

