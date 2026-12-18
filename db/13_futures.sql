-- 航小鱼：交易所（第三阶段：期货）—— 保证金、持仓、盯市结算、强平、穿仓兜底、到期实物交割
--
-- 撮合沿用 12_exchange.sql 的 ex_place_order（同一把咨询锁、同一套盘口索引）；本文件提供期货特有的部分。
--
-- 资金模型（每个用户一个保证金子账户 USER_MARGIN，首次交易期货时开户）：
--   占用 need  = Σ 合约 ⌈上一结算价 × 最坏持仓 × 初始保证金比例⌉ + Σ 未结束交割订单的卖方履约金
--               最坏持仓 = max(|净持仓 + 买挂单剩余|, |净持仓 − 卖挂单剩余|)，即"全部挂单都成交后"的持仓
--   维持 maint = Σ 合约 ⌈上一结算价 × |净持仓| × 维持保证金比例⌉ + 履约金
--   下单使占用增加时：可用 → 保证金补足到 need（MARGIN_IN），不足则拒绝下单
--   撤单、减仓、结算盈利后：保证金超出 need 的部分退回可用（MARGIN_OUT）
--
-- 盯市结算（每个结算周期一次，一个事务）：
--   本周期盈亏 = 净持仓 × 结算价 − 未结算成本（cost_points）
--   因为每笔成交一方 +q、一方 −q 且成交价相同，全体持仓的盈亏之和恒为 0 ——
--   所以一次结算只写 1 个 VARIATION 转移，每个有盈亏的持仓一条保证金流水，合计恰为 0。
--   亏损超过保证金时先从可用积分追加，仍不足（穿仓）由风险准备金补足（INSURANCE_COVER）。
--   结算后保证金低于 need 先自动追加；追加后仍低于维持保证金，撤掉该合约挂单并下市价强平单（source = LIQUIDATION）。
--
-- 到期交割：最后交易时间到达 → 停止交易并撤销全部挂单（EXPIRED）；交割时间到达 → 最后一次结算，
--   多空按开仓先后配对，每一对生成一条 ex_delivery：
--     买方用"保证金中不再需要的部分 + 可用积分"付清交割款 → 生成 FUTURES_DELIVERY 订单（DELIVERY_PAYMENT 进入托管）；
--     付不起 → BUYER_DEFAULT，买方空闲保证金罚没给卖方（DEFAULT_PENALTY），该对不交割。
--   卖方的履约金在订单结束前一直计入占用；订单因卖方超时未交付被判取消时罚没给买方。

-- =====================================================================
-- 工具函数
-- =====================================================================

-- 时间窗内成交量加权均价，按最小变动价位取整；窗内无成交时返回 p_default。
CREATE OR REPLACE FUNCTION hxy.ex_vwap(p_contract_id INTEGER, p_from TIMESTAMPTZ, p_to TIMESTAMPTZ, p_default BIGINT)
RETURNS BIGINT
LANGUAGE sql STABLE AS $$
    SELECT COALESCE((
        SELECT GREATEST(p.tick_size, (round(SUM(t.price::NUMERIC * t.qty) / SUM(t.qty) / p.tick_size) * p.tick_size)::BIGINT)
          FROM hxy.ex_trade t
          JOIN hxy.ex_contract c ON c.contract_id = t.contract_id
          JOIN hxy.ex_product p ON p.product_id = c.product_id
         WHERE t.contract_id = p_contract_id AND t.executed_at >= p_from AND t.executed_at < p_to
         GROUP BY p.tick_size), p_default);
$$;

-- 用户的保证金账户（没有则开户）。
CREATE OR REPLACE FUNCTION hxy.ex_margin_account(p_user_id BIGINT) RETURNS BIGINT
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO hxy.point_account (owner_type, user_id) VALUES ('USER_MARGIN', p_user_id)
    ON CONFLICT ON CONSTRAINT point_account_user_key DO NOTHING;
    RETURN hxy.account_of('USER_MARGIN', p_user_id);
END $$;

-- 保证金占用：p_maint = FALSE 为初始保证金（含挂单的最坏持仓），TRUE 为维持保证金（只看持仓）。
CREATE OR REPLACE FUNCTION hxy.ex_margin_need(p_user_id BIGINT, p_maint BOOLEAN DEFAULT FALSE) RETURNS BIGINT
LANGUAGE sql STABLE AS $$
    WITH pos AS (
        SELECT contract_id, net_qty FROM hxy.ex_position WHERE user_id = p_user_id AND net_qty <> 0
    ), ord AS (
        SELECT contract_id,
               SUM(qty - filled_qty) FILTER (WHERE side = 'BUY')  AS open_buy,
               SUM(qty - filled_qty) FILTER (WHERE side = 'SELL') AS open_sell
          FROM hxy.ex_order
         WHERE user_id = p_user_id AND status IN ('NEW', 'PARTIAL') AND NOT p_maint
         GROUP BY contract_id
    ), expo AS (
        SELECT contract_id,
               COALESCE(pos.net_qty, 0) AS n, COALESCE(ord.open_buy, 0) AS b, COALESCE(ord.open_sell, 0) AS s
          FROM pos FULL JOIN ord USING (contract_id)
    )
    SELECT COALESCE((
        SELECT SUM(ceil(c.prev_settle_price::NUMERIC * GREATEST(abs(e.n + e.b), abs(e.n - e.s))
                        * CASE WHEN p_maint THEN p.maint_margin_pct ELSE p.initial_margin_pct END / 100))::BIGINT
          FROM expo e
          JOIN hxy.ex_contract c ON c.contract_id = e.contract_id AND c.kind = 'FUTURES' AND c.status <> 'DELIVERED'
          JOIN hxy.ex_product p ON p.product_id = c.product_id), 0)
         + COALESCE((
        SELECT SUM(d.bond_points)
          FROM hxy.ex_delivery d
          JOIN hxy.trade_order o ON o.order_id = d.order_id
         WHERE d.seller_id = p_user_id AND o.status IN ('PENDING_DELIVERY', 'PENDING_RECEIPT', 'UNDER_REVIEW')), 0);
$$;

-- 把保证金调整到占用水平。返回调整后的保证金余额。
--   REQUIRE  不足则从可用补足，可用不够就报错（下单时）
--   TOPUP    不足则尽量从可用补足（结算后的追加保证金）
--   RELEASE  超出占用的部分退回可用
CREATE OR REPLACE FUNCTION hxy.ex_margin_sync(p_user_id BIGINT, p_mode TEXT) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_margin BIGINT := hxy.ex_margin_account(p_user_id);
    v_user   BIGINT := hxy.account_of('USER', p_user_id);
    v_need   BIGINT;
    v_bal    BIGINT;
    v_avail  BIGINT;
    v_amount BIGINT;
BEGIN
    PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_user, v_margin) ORDER BY account_id FOR UPDATE;
    v_need := hxy.ex_margin_need(p_user_id);
    SELECT balance_points INTO v_bal FROM hxy.point_account WHERE account_id = v_margin;
    SELECT balance_points INTO v_avail FROM hxy.point_account WHERE account_id = v_user;
    IF p_mode = 'RELEASE' THEN
        IF v_bal > v_need THEN
            PERFORM hxy.post_transfer('MARGIN_OUT', v_margin, v_user, v_bal - v_need);
            v_bal := v_need;
        END IF;
    ELSIF p_mode IN ('REQUIRE', 'TOPUP') THEN
        IF v_bal < v_need THEN
            v_amount := v_need - v_bal;
            IF p_mode = 'REQUIRE' AND v_avail < v_amount THEN
                RAISE EXCEPTION '积分不足：期货保证金需要 %，已有 %，可用积分 %', v_need, v_bal, v_avail;
            END IF;
            v_amount := LEAST(v_amount, v_avail);
            IF v_amount > 0 THEN
                PERFORM hxy.post_transfer('MARGIN_IN', v_user, v_margin, v_amount);
                v_bal := v_bal + v_amount;
            END IF;
        END IF;
    ELSE
        RAISE EXCEPTION '未知的保证金调整方式 %', p_mode;
    END IF;
    RETURN v_bal;
END $$;

-- =====================================================================
-- 管理员：上市期货合约
-- =====================================================================
-- 合约代码默认按交割年月命名（如 SPORT-2704）；演示合约可以指定代码与较短的结算周期。
CREATE OR REPLACE FUNCTION hxy.ex_list_futures(
    p_admin_id        BIGINT,
    p_product_id      INTEGER,
    p_ref_price       BIGINT,
    p_last_trade_at   TIMESTAMPTZ,
    p_delivery_at     TIMESTAMPTZ,
    p_settle_interval INTERVAL DEFAULT INTERVAL '1 day',
    p_symbol          TEXT DEFAULT NULL
) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    v_id   INTEGER;
    v_code TEXT;
    v_now  TIMESTAMPTZ := clock_timestamp();
BEGIN
    PERFORM hxy.assert_admin(p_admin_id);
    SELECT code INTO v_code FROM hxy.ex_product WHERE product_id = p_product_id AND status = 'ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION '品种 % 不存在或已停用', p_product_id; END IF;
    IF p_last_trade_at IS NULL OR p_delivery_at IS NULL OR p_last_trade_at <= v_now THEN
        RAISE EXCEPTION '最后交易时间必须晚于现在';
    END IF;
    IF p_delivery_at < p_last_trade_at THEN RAISE EXCEPTION '交割时间不能早于最后交易时间'; END IF;
    INSERT INTO hxy.ex_contract (product_id, kind, symbol, delivery_at, last_trade_at, settle_interval,
                                 next_settle_at, prev_settle_price)
    VALUES (p_product_id, 'FUTURES',
            COALESCE(upper(btrim(p_symbol)), v_code || '-' || to_char(p_delivery_at AT TIME ZONE 'Asia/Shanghai', 'YYMM')),
            p_delivery_at, p_last_trade_at, p_settle_interval,
            date_bin(p_settle_interval, v_now, TIMESTAMPTZ '2000-01-01 00:00:00+08') + p_settle_interval,
            p_ref_price)
    RETURNING contract_id INTO v_id;
    RETURN v_id;
END $$;

-- =====================================================================
-- 成交：更新挂单与双方持仓（调用方须已持有咨询锁并锁定双方挂单）
-- =====================================================================

-- 持仓变动 p_delta（买为正、卖为负）：净持仓、未结算成本、开仓均价、开仓时间。
CREATE OR REPLACE FUNCTION hxy.ex_position_apply(p_user_id BIGINT, p_contract_id INTEGER, p_delta INTEGER, p_price BIGINT)
RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    pos   hxy.ex_position%ROWTYPE;
    v_new INTEGER;
    v_avg NUMERIC;
    v_at  TIMESTAMPTZ;
BEGIN
    INSERT INTO hxy.ex_position (user_id, contract_id) VALUES (p_user_id, p_contract_id) ON CONFLICT DO NOTHING;
    SELECT * INTO pos FROM hxy.ex_position WHERE user_id = p_user_id AND contract_id = p_contract_id FOR UPDATE;
    v_new := pos.net_qty + p_delta;
    IF v_new = 0 THEN                                         -- 平仓
        v_avg := NULL; v_at := NULL;
    ELSIF pos.net_qty = 0 OR sign(v_new) <> sign(pos.net_qty) THEN  -- 开新仓或反手：以本次成交价开仓
        v_avg := p_price; v_at := clock_timestamp();
    ELSIF sign(p_delta) = sign(pos.net_qty) THEN              -- 加仓：加权平均
        v_avg := round((pos.avg_price * abs(pos.net_qty) + p_price * abs(p_delta)) / abs(v_new), 2);
        v_at := pos.opened_at;
    ELSE                                                      -- 减仓：均价不变
        v_avg := pos.avg_price; v_at := pos.opened_at;
    END IF;
    UPDATE hxy.ex_position
       SET net_qty = v_new, cost_points = cost_points + p_delta::BIGINT * p_price, avg_price = v_avg, opened_at = v_at
     WHERE user_id = p_user_id AND contract_id = p_contract_id;
END $$;

CREATE OR REPLACE FUNCTION hxy.ex_futures_fill(
    p_buy_id BIGINT, p_sell_id BIGINT, p_price BIGINT, p_qty INTEGER, p_taker_side TEXT
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    b       hxy.ex_order%ROWTYPE;
    s       hxy.ex_order%ROWTYPE;
    v_trade BIGINT;
BEGIN
    SELECT * INTO b FROM hxy.ex_order WHERE ex_order_id = p_buy_id;
    SELECT * INTO s FROM hxy.ex_order WHERE ex_order_id = p_sell_id;
    UPDATE hxy.ex_order
       SET filled_qty = filled_qty + p_qty,
           status = CASE WHEN filled_qty + p_qty = qty THEN 'FILLED' ELSE 'PARTIAL' END
     WHERE ex_order_id IN (p_buy_id, p_sell_id);
    -- 固定先买方后卖方的加锁顺序；同一合约的撮合已被咨询锁串行化
    PERFORM hxy.ex_position_apply(b.user_id, b.contract_id, p_qty, p_price);
    PERFORM hxy.ex_position_apply(s.user_id, s.contract_id, -p_qty, p_price);
    INSERT INTO hxy.ex_trade (contract_id, buy_order_id, sell_order_id, price, qty, taker_side, executed_at)
    VALUES (b.contract_id, p_buy_id, p_sell_id, p_price, p_qty, p_taker_side, clock_timestamp())
    RETURNING ex_trade_id INTO v_trade;
    RETURN v_trade;
END $$;

-- =====================================================================
-- 盯市结算（调用方须已持有咨询锁，且已把合约的 prev_settle_price 更新为本次结算价）
-- 返回强平的户数。p_liquidate = FALSE 用于交割前的最后一次结算（不再强平）。
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_settle_futures(p_contract_id INTEGER, p_settlement_id BIGINT, p_liquidate BOOLEAN)
RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    c          hxy.ex_contract%ROWTYPE;
    v_price    BIGINT;
    v_users    BIGINT[];
    v_ins      BIGINT := hxy.account_of('PLATFORM_INSURANCE');
    v_ins_bal  BIGINT;
    r          RECORD;
    v_short    BIGINT;
    v_topup    BIGINT;
    v_accounts BIGINT[];
    v_deltas   BIGINT[];
    v_u        BIGINT;
    v_net      INTEGER;
    v_liq      INTEGER := 0;
    v_bal      BIGINT;
BEGIN
    SELECT * INTO c FROM hxy.ex_contract WHERE contract_id = p_contract_id;
    v_price := c.prev_settle_price;
    SELECT array_agg(user_id ORDER BY user_id) INTO v_users FROM hxy.ex_position
     WHERE contract_id = p_contract_id AND (net_qty <> 0 OR cost_points <> 0);
    IF v_users IS NULL THEN RETURN 0; END IF;

    -- 1. 一次性按 account_id 升序锁住所有相关账户（持仓人的可用与保证金、风险准备金），避免与下单死锁
    PERFORM hxy.ex_margin_account(u) FROM unnest(v_users) AS u;
    PERFORM account_id FROM hxy.point_account
     WHERE (user_id = ANY (v_users) AND owner_type IN ('USER', 'USER_MARGIN')) OR account_id = v_ins
     ORDER BY account_id FOR UPDATE;

    -- 2. 亏损超过保证金：先从可用积分追加，仍不足（穿仓）由风险准备金补足
    FOR r IN
        SELECT p.user_id, p.net_qty::BIGINT * v_price - p.cost_points AS pnl,
               m.account_id AS margin_acc, m.balance_points AS margin_bal,
               a.account_id AS user_acc, a.balance_points AS avail
          FROM hxy.ex_position p
          JOIN hxy.point_account m ON m.user_id = p.user_id AND m.owner_type = 'USER_MARGIN'
          JOIN hxy.point_account a ON a.user_id = p.user_id AND a.owner_type = 'USER'
         WHERE p.contract_id = p_contract_id
           AND -(p.net_qty::BIGINT * v_price - p.cost_points) > m.balance_points
         ORDER BY p.user_id
    LOOP
        v_short := -r.pnl - r.margin_bal;
        v_topup := LEAST(v_short, r.avail);
        IF v_topup > 0 THEN
            PERFORM hxy.post_transfer('MARGIN_IN', r.user_acc, r.margin_acc, v_topup);
            v_short := v_short - v_topup;
        END IF;
        IF v_short > 0 THEN
            SELECT balance_points INTO v_ins_bal FROM hxy.point_account WHERE account_id = v_ins;
            IF v_ins_bal < v_short THEN
                RAISE EXCEPTION '风险准备金不足：穿仓 %，准备金余额 %', v_short, v_ins_bal;
            END IF;
            PERFORM hxy.post_transfer('INSURANCE_COVER', v_ins, r.margin_acc, v_short, p_settlement_id => p_settlement_id);
        END IF;
    END LOOP;

    -- 3. 一个 VARIATION 转移，每个有盈亏的持仓一条保证金流水；合计为 0 由多空守恒保证、由记账触发器在提交时验证
    SELECT array_agg(m.account_id ORDER BY m.account_id),
           array_agg(p.net_qty::BIGINT * v_price - p.cost_points ORDER BY m.account_id)
      INTO v_accounts, v_deltas
      FROM hxy.ex_position p
      JOIN hxy.point_account m ON m.user_id = p.user_id AND m.owner_type = 'USER_MARGIN'
     WHERE p.contract_id = p_contract_id AND p.net_qty::BIGINT * v_price - p.cost_points <> 0;
    IF v_accounts IS NOT NULL THEN
        PERFORM hxy.post_transfer_legs('VARIATION', v_accounts, v_deltas, p_settlement_id => p_settlement_id);
    END IF;
    UPDATE hxy.ex_position
       SET realized_pnl = realized_pnl + (net_qty::BIGINT * v_price - cost_points),
           cost_points = net_qty::BIGINT * v_price
     WHERE contract_id = p_contract_id AND (net_qty <> 0 OR cost_points <> 0);

    -- 4. 追加保证金、强平、退回盈利
    FOREACH v_u IN ARRAY v_users LOOP
        IF p_liquidate THEN
            v_bal := hxy.ex_margin_sync(v_u, 'TOPUP');
            SELECT net_qty INTO v_net FROM hxy.ex_position WHERE user_id = v_u AND contract_id = p_contract_id;
            IF v_net <> 0 AND v_bal < hxy.ex_margin_need(v_u, TRUE)
               AND c.status = 'TRADING' AND clock_timestamp() < c.last_trade_at THEN
                PERFORM hxy.ex_cancel_locked(o.ex_order_id) FROM hxy.ex_order o
                  WHERE o.contract_id = p_contract_id AND o.user_id = v_u AND o.status IN ('NEW', 'PARTIAL');
                PERFORM hxy.ex_place_order(p_contract_id, v_u, CASE WHEN v_net > 0 THEN 'SELL' ELSE 'BUY' END,
                                           'MARKET', NULL, abs(v_net), 'LIQUIDATION');
                v_liq := v_liq + 1;
            END IF;
        END IF;
        PERFORM hxy.ex_margin_sync(v_u, 'RELEASE');
    END LOOP;
    RETURN v_liq;
END $$;

-- =====================================================================
-- 到期与交割（定时任务）
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.ex_deliver_contract(p_contract_id INTEGER) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    c        hxy.ex_contract%ROWTYPE;
    prod     hxy.ex_product%ROWTYPE;
    v_now    TIMESTAMPTZ := clock_timestamp();
    v_price  BIGINT;
    v_sid    BIGINT;
    v_escrow BIGINT := hxy.account_of('PLATFORM_ESCROW');
    v_users  BIGINT[];
    l_users  BIGINT[];  l_qty INTEGER[];
    s_users  BIGINT[];  s_qty INTEGER[];
    i INTEGER := 1;  j INTEGER := 1;
    v_q      INTEGER;
    v_amount BIGINT;
    v_bond   BIGINT;
    v_margin BIGINT;  v_mbal BIGINT;  v_user BIGINT;  v_avail BIGINT;
    v_free   BIGINT;  v_from_m BIGINT;
    v_listing BIGINT; v_order BIGINT; v_delivery BIGINT;
    v_count  INTEGER := 0;
    v_u      BIGINT;
BEGIN
    PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), p_contract_id);
    SELECT * INTO c FROM hxy.ex_contract WHERE contract_id = p_contract_id FOR UPDATE;
    IF c.kind <> 'FUTURES' OR c.status <> 'EXPIRED' THEN
        RAISE EXCEPTION '合约 % 不是已到期的期货合约', c.symbol;
    END IF;
    SELECT * INTO prod FROM hxy.ex_product WHERE product_id = c.product_id;

    -- 1. 最后一次结算：交割价 = 最后一个结算周期内的成交量加权均价（无成交沿用上一结算价）
    v_price := hxy.ex_vwap(p_contract_id, c.last_trade_at - c.settle_interval, c.last_trade_at, c.prev_settle_price);
    INSERT INTO hxy.ex_settlement (contract_id, price, volume, settled_at)
    VALUES (p_contract_id, v_price,
            (SELECT COALESCE(SUM(qty), 0) FROM hxy.ex_trade WHERE contract_id = p_contract_id
                AND executed_at >= c.last_trade_at - c.settle_interval), v_now)
    RETURNING settlement_id INTO v_sid;
    UPDATE hxy.ex_contract SET prev_settle_price = v_price WHERE contract_id = p_contract_id;
    PERFORM hxy.ex_settle_futures(p_contract_id, v_sid, FALSE);

    -- 2. 多空按开仓先后排队，然后清零持仓（多空守恒在清零后仍然成立）
    SELECT array_agg(user_id ORDER BY opened_at, user_id), array_agg(net_qty ORDER BY opened_at, user_id)
      INTO l_users, l_qty FROM hxy.ex_position WHERE contract_id = p_contract_id AND net_qty > 0;
    SELECT array_agg(user_id ORDER BY opened_at, user_id), array_agg(-net_qty ORDER BY opened_at, user_id)
      INTO s_users, s_qty FROM hxy.ex_position WHERE contract_id = p_contract_id AND net_qty < 0;
    v_users := COALESCE(l_users, '{}') || COALESCE(s_users, '{}');
    UPDATE hxy.ex_position SET net_qty = 0, cost_points = 0, avg_price = NULL, opened_at = NULL
     WHERE contract_id = p_contract_id AND net_qty <> 0;
    PERFORM account_id FROM hxy.point_account
     WHERE (user_id = ANY (v_users) AND owner_type IN ('USER', 'USER_MARGIN')) OR account_id = v_escrow
     ORDER BY account_id FOR UPDATE;

    -- 3. 逐对交割
    WHILE l_users IS NOT NULL AND i <= array_length(l_users, 1) AND j <= array_length(s_users, 1) LOOP
        v_q := LEAST(l_qty[i], s_qty[j]);
        v_amount := v_price * v_q;
        v_bond := ceil(v_amount * prod.initial_margin_pct / 100.0)::BIGINT;
        v_margin := hxy.account_of('USER_MARGIN', l_users[i]);
        v_user := hxy.account_of('USER', l_users[i]);
        SELECT balance_points INTO v_mbal FROM hxy.point_account WHERE account_id = v_margin;
        SELECT balance_points INTO v_avail FROM hxy.point_account WHERE account_id = v_user;
        -- 买方保证金里"本合约以外不再需要"的部分可以抵交割款
        v_free := GREATEST(0, v_mbal - hxy.ex_margin_need(l_users[i]));
        v_from_m := LEAST(v_free, v_amount);
        IF v_avail >= v_amount - v_from_m THEN
            INSERT INTO hxy.listing (seller_id, category_id, title, description, condition_level,
                                     current_price_points, status, relist_blocked)
            VALUES (s_users[j], prod.category_id, format('%s × %s', prod.name, v_q),
                    format('期货交割：%s，交割价 %s 积分 / %s，数量 %s。%s', c.symbol, v_price, prod.unit_desc, v_q, prod.description),
                    prod.condition_level, v_amount, 'TRADING', TRUE)
            RETURNING listing_id INTO v_listing;
            INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at, paid_at)
            VALUES (v_listing, l_users[i], v_amount, 'PENDING_DELIVERY', 'FUTURES_DELIVERY', v_now, v_now)
            RETURNING order_id INTO v_order;
            INSERT INTO hxy.ex_delivery (contract_id, buyer_id, seller_id, qty, price, bond_points, outcome, order_id, delivered_at)
            VALUES (p_contract_id, l_users[i], s_users[j], v_q, v_price, v_bond, 'ORDER', v_order, v_now);
            PERFORM hxy.post_transfer_legs('DELIVERY_PAYMENT', ARRAY[v_margin, v_user, v_escrow],
                                           ARRAY[-v_from_m, -(v_amount - v_from_m), v_amount], p_order_id => v_order);
        ELSE
            INSERT INTO hxy.ex_delivery (contract_id, buyer_id, seller_id, qty, price, bond_points, outcome, delivered_at)
            VALUES (p_contract_id, l_users[i], s_users[j], v_q, v_price, v_bond, 'BUYER_DEFAULT', v_now)
            RETURNING delivery_id INTO v_delivery;
            IF LEAST(v_bond, v_free) > 0 THEN
                PERFORM hxy.post_transfer('DEFAULT_PENALTY', v_margin, hxy.account_of('USER', s_users[j]),
                                          LEAST(v_bond, v_free), p_delivery_id => v_delivery);
            END IF;
        END IF;
        v_count := v_count + 1;
        l_qty[i] := l_qty[i] - v_q;
        s_qty[j] := s_qty[j] - v_q;
        IF l_qty[i] = 0 THEN i := i + 1; END IF;
        IF s_qty[j] = 0 THEN j := j + 1; END IF;
    END LOOP;

    UPDATE hxy.ex_contract SET status = 'DELIVERED' WHERE contract_id = p_contract_id;
    -- 4. 卖方的占用变为履约金；其余保证金退回可用
    FOREACH v_u IN ARRAY v_users LOOP
        PERFORM hxy.ex_margin_sync(v_u, 'TOPUP');
        PERFORM hxy.ex_margin_sync(v_u, 'RELEASE');
    END LOOP;
    RETURN v_count;
END $$;

-- 到达最后交易时间的合约停止交易并撤单；到达交割时间的合约执行交割。返回处理的合约数。
CREATE OR REPLACE FUNCTION hxy.ex_expire_and_deliver(p_limit INTEGER DEFAULT 20) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    c       RECORD;
    v_count INTEGER := 0;
    v_now   TIMESTAMPTZ := clock_timestamp();
BEGIN
    FOR c IN SELECT contract_id FROM hxy.ex_contract
              WHERE kind = 'FUTURES' AND status IN ('TRADING', 'HALTED') AND last_trade_at <= v_now
              ORDER BY contract_id FOR UPDATE SKIP LOCKED LIMIT p_limit
    LOOP
        PERFORM pg_advisory_xact_lock(hxy.ex_lock_class(), c.contract_id);
        PERFORM hxy.ex_cancel_locked(o.ex_order_id) FROM hxy.ex_order o
          WHERE o.contract_id = c.contract_id AND o.status IN ('NEW', 'PARTIAL')
          ORDER BY o.ex_order_id;
        UPDATE hxy.ex_contract SET status = 'EXPIRED' WHERE contract_id = c.contract_id;
        v_count := v_count + 1;
    END LOOP;
    FOR c IN SELECT contract_id FROM hxy.ex_contract
              WHERE kind = 'FUTURES' AND status = 'EXPIRED' AND delivery_at <= v_now
              ORDER BY contract_id FOR UPDATE SKIP LOCKED LIMIT p_limit
    LOOP
        PERFORM hxy.ex_deliver_contract(c.contract_id);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END $$;

-- 交割订单因卖方超时未交付被判取消：卖方履约金（以保证金余额为限）罚没给买方。
CREATE OR REPLACE FUNCTION hxy.ex_delivery_seller_default(p_order_id BIGINT) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    d       hxy.ex_delivery%ROWTYPE;
    v_from  BIGINT;
    v_to    BIGINT;
    v_bal   BIGINT;
    v_pen   BIGINT;
BEGIN
    SELECT * INTO d FROM hxy.ex_delivery WHERE order_id = p_order_id;
    IF NOT FOUND THEN RETURN 0; END IF;
    v_from := hxy.ex_margin_account(d.seller_id);
    v_to := hxy.account_of('USER', d.buyer_id);
    PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_from, v_to) ORDER BY account_id FOR UPDATE;
    SELECT balance_points INTO v_bal FROM hxy.point_account WHERE account_id = v_from;
    v_pen := LEAST(d.bond_points, v_bal);
    IF v_pen > 0 THEN
        PERFORM hxy.post_transfer('DEFAULT_PENALTY', v_from, v_to, v_pen, p_delivery_id => d.delivery_id);
    END IF;
    RETURN v_pen;
END $$;

-- 定时任务：把所有保证金账户超出占用的部分退回可用（交割订单完成后释放卖方履约金、被动成交后的减仓等）。
CREATE OR REPLACE FUNCTION hxy.ex_sweep_margin() RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    r       RECORD;
    v_count INTEGER := 0;
BEGIN
    FOR r IN SELECT user_id, balance_points FROM hxy.point_account
              WHERE owner_type = 'USER_MARGIN' AND balance_points > 0 ORDER BY user_id
    LOOP
        IF r.balance_points > hxy.ex_margin_need(r.user_id) THEN
            PERFORM hxy.ex_margin_sync(r.user_id, 'RELEASE');
            v_count := v_count + 1;
        END IF;
    END LOOP;
    RETURN v_count;
END $$;

-- 风险准备金注资（管理员）。
CREATE OR REPLACE FUNCTION hxy.ex_fund_insurance(p_admin_id BIGINT, p_amount BIGINT) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_issuer BIGINT := hxy.account_of('PLATFORM_ISSUER');
    v_ins    BIGINT := hxy.account_of('PLATFORM_INSURANCE');
BEGIN
    PERFORM hxy.assert_admin(p_admin_id);
    IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION '注资金额必须为正'; END IF;
    PERFORM account_id FROM hxy.point_account WHERE account_id IN (v_issuer, v_ins) ORDER BY account_id FOR UPDATE;
    RETURN hxy.post_transfer('INSURANCE_FUND', v_issuer, v_ins, p_amount);
END $$;

-- =====================================================================
-- 视图
-- =====================================================================

-- 持仓明细：最新价、浮动盈亏（相对开仓均价）、未结算盈亏（相对上次结算，即下次结算将划转的金额）、持仓保证金。
CREATE OR REPLACE VIEW hxy.v_ex_positions AS
SELECT p.user_id, p.contract_id, t.symbol, t.product_name, t.status AS contract_status,
       t.delivery_at, t.last_trade_at, t.next_settle_at,
       p.net_qty, p.avg_price, t.last_price, t.prev_settle_price,
       round((t.last_price - p.avg_price) * p.net_qty, 2) AS float_pnl,
       p.net_qty::BIGINT * t.last_price - p.cost_points AS unsettled_pnl,
       p.realized_pnl,
       ceil(t.prev_settle_price::NUMERIC * abs(p.net_qty) * pr.initial_margin_pct / 100)::BIGINT AS position_margin,
       ceil(t.prev_settle_price::NUMERIC * abs(p.net_qty) * pr.maint_margin_pct / 100)::BIGINT AS maint_margin,
       pr.initial_margin_pct, pr.maint_margin_pct, p.opened_at, p.updated_at
  FROM hxy.ex_position p
  JOIN hxy.v_ex_ticker t ON t.contract_id = p.contract_id
  JOIN hxy.ex_product pr ON pr.product_id = t.product_id
 WHERE p.net_qty <> 0 OR p.cost_points <> 0;

-- 保证金账户：余额、占用、维持线、权益（余额 + 全部未结算盈亏）与风险度（权益 / 维持保证金）。
CREATE OR REPLACE VIEW hxy.v_ex_margin AS
SELECT a.user_id, a.balance_points AS margin_points,
       hxy.ex_margin_need(a.user_id) AS need_points,
       hxy.ex_margin_need(a.user_id, TRUE) AS maint_points,
       a.balance_points + COALESCE(u.unsettled, 0) AS equity_points,
       COALESCE(u.unsettled, 0) AS unsettled_pnl,
       CASE WHEN hxy.ex_margin_need(a.user_id, TRUE) > 0
            THEN round((a.balance_points + COALESCE(u.unsettled, 0)) * 100.0 / hxy.ex_margin_need(a.user_id, TRUE), 1)
       END AS risk_pct
  FROM hxy.point_account a
  LEFT JOIN LATERAL (SELECT SUM(unsettled_pnl) AS unsettled FROM hxy.v_ex_positions v
                      WHERE v.user_id = a.user_id) u ON TRUE
 WHERE a.owner_type = 'USER_MARGIN';

-- 持仓审计：净持仓必须等于该用户在该合约全部成交的带符号数量之和（已交割的合约为 0）。
CREATE OR REPLACE VIEW hxy.v_ex_position_audit AS
SELECT p.user_id, p.contract_id, p.net_qty,
       CASE WHEN c.status = 'DELIVERED' THEN 0
            ELSE COALESCE((SELECT SUM(CASE WHEN b.user_id = p.user_id THEN t.qty ELSE 0 END)
                                - SUM(CASE WHEN s.user_id = p.user_id THEN t.qty ELSE 0 END)
                             FROM hxy.ex_trade t
                             JOIN hxy.ex_order b ON b.ex_order_id = t.buy_order_id
                             JOIN hxy.ex_order s ON s.ex_order_id = t.sell_order_id
                            WHERE t.contract_id = p.contract_id
                              AND (b.user_id = p.user_id OR s.user_id = p.user_id)), 0)
       END AS traded_net_qty
  FROM hxy.ex_position p
  JOIN hxy.ex_contract c ON c.contract_id = p.contract_id;

-- 每次结算的盯市划转：盈利合计、亏损合计（两者相等）、涉及户数、穿仓补偿。
CREATE OR REPLACE VIEW hxy.v_ex_settlement_flow AS
SELECT s.settlement_id, s.contract_id, c.symbol, s.price, s.volume, s.settled_at,
       COALESCE(v.gain, 0) AS gain_points, COALESCE(v.loss, 0) AS loss_points, COALESCE(v.legs, 0) AS legs,
       COALESCE(v.gain, 0) - COALESCE(v.loss, 0) AS net_points,
       COALESCE(ic.cover, 0) AS insurance_cover_points
  FROM hxy.ex_settlement s
  JOIN hxy.ex_contract c ON c.contract_id = s.contract_id
  LEFT JOIN LATERAL (SELECT SUM(b.delta_points) FILTER (WHERE b.delta_points > 0) AS gain,
                            -SUM(b.delta_points) FILTER (WHERE b.delta_points < 0) AS loss,
                            COUNT(*) AS legs
                       FROM hxy.point_transfer t JOIN hxy.balance_ledger b ON b.transfer_id = t.transfer_id
                      WHERE t.settlement_id = s.settlement_id AND t.event_type = 'VARIATION') v ON TRUE
  LEFT JOIN LATERAL (SELECT SUM(b.delta_points) AS cover
                       FROM hxy.point_transfer t JOIN hxy.balance_ledger b ON b.transfer_id = t.transfer_id
                      WHERE t.settlement_id = s.settlement_id AND t.event_type = 'INSURANCE_COVER'
                        AND b.delta_points > 0) ic ON TRUE
 WHERE c.kind = 'FUTURES';

-- 交割记录（含订单状态）。
CREATE OR REPLACE VIEW hxy.v_ex_deliveries AS
SELECT d.delivery_id, d.contract_id, c.symbol, d.buyer_id, d.seller_id, d.qty, d.price,
       d.qty::BIGINT * d.price AS amount_points, d.bond_points, d.outcome, d.order_id,
       o.status AS order_status, d.delivered_at
  FROM hxy.ex_delivery d
  JOIN hxy.ex_contract c ON c.contract_id = d.contract_id
  LEFT JOIN hxy.trade_order o ON o.order_id = d.order_id;

-- 个人资产构成（看板）：总资产 = 可用积分 + 订单托管 + 拍卖冻结 + 现货挂单冻结 + 期货保证金 + 期货未结算盈亏。
-- 前五项都是真实的账户余额或可由业务表算出的占用（与平台对账视图的"义务"同口径）；
-- 未结算盈亏是按最新价估算、下次结算才会划转的浮动部分，所以单独列出。
CREATE OR REPLACE VIEW hxy.v_user_assets AS
SELECT x.*,
       x.available_points + x.escrow_points + x.auction_hold_points + x.spot_hold_points
           + x.margin_points + x.unsettled_pnl AS total_points
  FROM (
    SELECT s.user_id, s.spendable_points AS available_points, s.escrow_points,
           s.frozen_points AS auction_hold_points,
           COALESCE((SELECT SUM((o.qty - o.filled_qty)::BIGINT * o.price)
                       FROM hxy.ex_order o JOIN hxy.ex_contract c ON c.contract_id = o.contract_id
                      WHERE o.user_id = s.user_id AND c.kind = 'SPOT' AND o.side = 'BUY'
                        AND o.status IN ('NEW', 'PARTIAL')), 0) AS spot_hold_points,
           COALESCE((SELECT balance_points FROM hxy.point_account
                      WHERE owner_type = 'USER_MARGIN' AND user_id = s.user_id), 0) AS margin_points,
           COALESCE((SELECT SUM(p.unsettled_pnl) FROM hxy.v_ex_positions p WHERE p.user_id = s.user_id), 0)::BIGINT
               AS unsettled_pnl
      FROM hxy.v_user_account_summary s
  ) x;
