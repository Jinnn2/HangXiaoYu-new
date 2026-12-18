-- 航小鱼：拍卖模块（英式加价拍，价高者得）存储过程与视图
-- 一次 SELECT 调用即一个原子事务。锁顺序：拍卖 → 商品 → 积分账户（按 account_id 升序）。
--
-- 资金流：出价时积分从出价人冻结到"拍卖冻结"账户（BID_HOLD）；被超越时原额退回（BID_RELEASE）；
-- 结拍成交时冻结的领先出价转入订单托管（AUCTION_PAYMENT），之后与一口价订单走同一套交付、收货、结算流程。

-- 防狙击：结束前这段时间内出价，结束时间顺延到"出价时刻 + 这段时间"。
CREATE OR REPLACE FUNCTION hxy.auction_snipe_window() RETURNS INTERVAL
LANGUAGE sql IMMUTABLE AS $$ SELECT INTERVAL '60 seconds' $$;

-- 在同一事务中完成一次两腿积分转移：from −amount、to +amount，并写入转移与两条流水。
-- 调用方负责事先按 account_id 升序锁定账户、检查余额；余额约束与提交时记账检查兜底。
CREATE OR REPLACE FUNCTION hxy.post_transfer(
    p_event      TEXT,
    p_from       BIGINT,
    p_to         BIGINT,
    p_amount     BIGINT,
    p_order_id   BIGINT DEFAULT NULL,
    p_bid_id     BIGINT DEFAULT NULL,
    p_ex_order_id BIGINT DEFAULT NULL,
    p_settlement_id BIGINT DEFAULT NULL,
    p_delivery_id BIGINT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_transfer_id BIGINT;
BEGIN
    UPDATE hxy.point_account SET balance_points = balance_points - p_amount WHERE account_id = p_from;
    UPDATE hxy.point_account SET balance_points = balance_points + p_amount WHERE account_id = p_to;
    INSERT INTO hxy.point_transfer (event_type, occurred_at, order_id, bid_id, ex_order_id, settlement_id, delivery_id)
    VALUES (p_event, clock_timestamp(), p_order_id, p_bid_id, p_ex_order_id, p_settlement_id, p_delivery_id)
    RETURNING transfer_id INTO v_transfer_id;
    INSERT INTO hxy.balance_ledger (transfer_id, account_id, delta_points)
    VALUES (v_transfer_id, p_from, -p_amount), (v_transfer_id, p_to, p_amount);
    RETURN v_transfer_id;
END $$;

-- 多腿转移：p_accounts[i] 变动 p_deltas[i]（为 0 的腿跳过）。合计为 0 由提交时的记账检查保证。
CREATE OR REPLACE FUNCTION hxy.post_transfer_legs(
    p_event         TEXT,
    p_accounts      BIGINT[],
    p_deltas        BIGINT[],
    p_order_id      BIGINT DEFAULT NULL,
    p_settlement_id BIGINT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_transfer_id BIGINT;
BEGIN
    INSERT INTO hxy.point_transfer (event_type, occurred_at, order_id, settlement_id)
    VALUES (p_event, clock_timestamp(), p_order_id, p_settlement_id)
    RETURNING transfer_id INTO v_transfer_id;
    UPDATE hxy.point_account a SET balance_points = a.balance_points + l.delta
      FROM unnest(p_accounts, p_deltas) AS l(account_id, delta)
     WHERE a.account_id = l.account_id AND l.delta <> 0;
    INSERT INTO hxy.balance_ledger (transfer_id, account_id, delta_points)
    SELECT v_transfer_id, l.account_id, l.delta
      FROM unnest(p_accounts, p_deltas) AS l(account_id, delta)
     WHERE l.delta <> 0;
    RETURN v_transfer_id;
END $$;

CREATE OR REPLACE FUNCTION hxy.account_of(p_owner_type TEXT, p_user_id BIGINT DEFAULT NULL)
RETURNS BIGINT
LANGUAGE sql STABLE AS $$
    SELECT account_id FROM hxy.point_account
     WHERE owner_type = p_owner_type AND user_id IS NOT DISTINCT FROM p_user_id;
$$;

-- =====================================================================
-- 发起、撤销
-- =====================================================================

-- 卖家把一件在售或下架的商品转为拍卖。p_starts_at 为空表示立即开始。
CREATE OR REPLACE FUNCTION hxy.create_auction(
    p_listing_id    BIGINT,
    p_seller_id     BIGINT,
    p_start_price   BIGINT,
    p_min_increment BIGINT,
    p_reserve_price BIGINT,
    p_duration      INTERVAL,
    p_starts_at     TIMESTAMPTZ DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_listing hxy.listing%ROWTYPE;
    v_now     TIMESTAMPTZ := clock_timestamp();
    v_start   TIMESTAMPTZ := COALESCE(p_starts_at, clock_timestamp());
    v_id      BIGINT;
BEGIN
    PERFORM hxy.assert_active_user(p_seller_id);
    IF p_duration IS NULL OR p_duration < INTERVAL '1 minute' OR p_duration > INTERVAL '7 days' THEN
        RAISE EXCEPTION '拍卖时长必须在 1 分钟到 7 天之间';
    END IF;
    IF v_start < v_now - INTERVAL '1 minute' OR v_start > v_now + INTERVAL '7 days' THEN
        RAISE EXCEPTION '开始时间必须在现在到 7 天之内';
    END IF;
    IF p_start_price IS NULL OR p_start_price <= 0 OR p_min_increment IS NULL OR p_min_increment <= 0 THEN
        RAISE EXCEPTION '起拍价和加价幅度必须是正整数积分';
    END IF;
    IF p_reserve_price IS NOT NULL AND p_reserve_price < p_start_price THEN
        RAISE EXCEPTION '保留价不能低于起拍价';
    END IF;

    v_listing := hxy.lock_own_listing(p_listing_id, p_seller_id);
    IF v_listing.status NOT IN ('ON_SALE', 'OFF_SHELF') THEN
        RAISE EXCEPTION '商品 % 当前状态不能发起拍卖', p_listing_id;
    END IF;
    IF v_listing.relist_blocked THEN
        RAISE EXCEPTION '商品 % 已被管理员禁止再售', p_listing_id;
    END IF;

    UPDATE hxy.listing SET status = 'AUCTION' WHERE listing_id = p_listing_id;
    INSERT INTO hxy.auction (listing_id, start_price_points, min_increment_points, reserve_price_points,
                             starts_at, original_ends_at, ends_at)
    VALUES (p_listing_id, p_start_price, p_min_increment, p_reserve_price,
            v_start, v_start + p_duration, v_start + p_duration)
    RETURNING auction_id INTO v_id;
    RETURN v_id;
END $$;

-- 终止一场开放的拍卖：退回领先出价，拍卖记为撤销，商品回到下架。调用方须已锁定该拍卖。
CREATE OR REPLACE FUNCTION hxy.abort_auction(p_auction_id BIGINT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    v_auction hxy.auction%ROWTYPE;
    v_lead    hxy.auction_bid%ROWTYPE;
BEGIN
    SELECT * INTO v_auction FROM hxy.auction WHERE auction_id = p_auction_id FOR UPDATE;
    IF v_auction.status <> 'OPEN' THEN
        RAISE EXCEPTION '拍卖 % 已结束', p_auction_id;
    END IF;
    PERFORM 1 FROM hxy.listing WHERE listing_id = v_auction.listing_id FOR UPDATE;
    SELECT * INTO v_lead FROM hxy.auction_bid
     WHERE auction_id = p_auction_id AND status = 'LEADING' FOR UPDATE;
    IF FOUND THEN
        PERFORM account_id FROM hxy.point_account
         WHERE account_id IN (hxy.account_of('USER', v_lead.bidder_id), hxy.account_of('PLATFORM_AUCTION_HOLD'))
         ORDER BY account_id FOR UPDATE;
        UPDATE hxy.auction_bid SET status = 'RELEASED' WHERE bid_id = v_lead.bid_id;
        PERFORM hxy.post_transfer('BID_RELEASE', hxy.account_of('PLATFORM_AUCTION_HOLD'),
                                  hxy.account_of('USER', v_lead.bidder_id), v_lead.amount_points,
                                  p_bid_id => v_lead.bid_id);
    END IF;
    UPDATE hxy.auction SET status = 'CANCELED', closed_at = clock_timestamp() WHERE auction_id = p_auction_id;
    UPDATE hxy.listing SET status = 'OFF_SHELF' WHERE listing_id = v_auction.listing_id;
END $$;

-- 卖家撤销：只有还没有人出价时可以撤销。
CREATE OR REPLACE FUNCTION hxy.cancel_auction(p_auction_id BIGINT, p_seller_id BIGINT) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    v_auction hxy.auction%ROWTYPE;
BEGIN
    SELECT * INTO v_auction FROM hxy.auction WHERE auction_id = p_auction_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '拍卖 % 不存在', p_auction_id; END IF;
    IF (SELECT seller_id FROM hxy.listing WHERE listing_id = v_auction.listing_id) IS DISTINCT FROM p_seller_id THEN
        RAISE EXCEPTION '只有卖家可以撤销拍卖 %', p_auction_id;
    END IF;
    IF v_auction.status <> 'OPEN' THEN
        RAISE EXCEPTION '拍卖 % 已结束', p_auction_id;
    END IF;
    IF EXISTS (SELECT 1 FROM hxy.auction_bid WHERE auction_id = p_auction_id) THEN
        RAISE EXCEPTION '拍卖 % 已有人出价，不能撤销', p_auction_id;
    END IF;
    PERFORM hxy.abort_auction(p_auction_id);
END $$;

-- =====================================================================
-- 出价
-- =====================================================================
CREATE OR REPLACE FUNCTION hxy.place_bid(
    p_auction_id BIGINT,
    p_bidder_id  BIGINT,
    p_amount     BIGINT
) RETURNS BIGINT
LANGUAGE plpgsql AS $$
DECLARE
    v_auction   hxy.auction%ROWTYPE;
    v_seller_id BIGINT;
    v_lead      hxy.auction_bid%ROWTYPE;
    v_has_lead  BOOLEAN;
    v_min       BIGINT;
    v_now       TIMESTAMPTZ;
    v_bidder_acct BIGINT := hxy.account_of('USER', p_bidder_id);
    v_hold_acct   BIGINT := hxy.account_of('PLATFORM_AUCTION_HOLD');
    v_available BIGINT;
    v_bid_id    BIGINT;
BEGIN
    -- 1. 锁拍卖行：同一场拍卖的出价完全串行；拿到锁之后再读时间和领先价。
    SELECT * INTO v_auction FROM hxy.auction WHERE auction_id = p_auction_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '拍卖 % 不存在', p_auction_id; END IF;
    v_now := clock_timestamp();
    IF v_auction.status <> 'OPEN' OR v_now >= v_auction.ends_at THEN
        RAISE EXCEPTION '拍卖 % 已结束', p_auction_id;
    END IF;
    IF v_now < v_auction.starts_at THEN
        RAISE EXCEPTION '拍卖 % 尚未开始', p_auction_id;
    END IF;
    SELECT seller_id INTO v_seller_id FROM hxy.listing WHERE listing_id = v_auction.listing_id;
    IF v_seller_id = p_bidder_id THEN
        RAISE EXCEPTION '卖家不能参与自己的拍卖';
    END IF;
    PERFORM hxy.assert_active_user(p_bidder_id);

    SELECT * INTO v_lead FROM hxy.auction_bid
     WHERE auction_id = p_auction_id AND status = 'LEADING' FOR UPDATE;
    v_has_lead := FOUND;
    v_min := CASE WHEN v_has_lead THEN v_lead.amount_points + v_auction.min_increment_points
                  ELSE v_auction.start_price_points END;
    IF p_amount IS NULL OR p_amount < v_min THEN
        RAISE EXCEPTION '出价至少为 % 积分', v_min;
    END IF;

    -- 2. 按编号顺序锁出价人、上一位领先者、拍卖冻结账户
    PERFORM account_id FROM hxy.point_account
     WHERE account_id IN (v_bidder_acct, v_hold_acct,
                          CASE WHEN v_has_lead THEN hxy.account_of('USER', v_lead.bidder_id) END)
     ORDER BY account_id FOR UPDATE;
    SELECT balance_points INTO v_available FROM hxy.point_account WHERE account_id = v_bidder_acct;
    IF v_has_lead AND v_lead.bidder_id = p_bidder_id THEN
        v_available := v_available + v_lead.amount_points;  -- 自己加价：原冻结会先退回
    END IF;
    IF v_available < p_amount THEN
        RAISE EXCEPTION '积分不足：可用 %，需要 %', v_available, p_amount;
    END IF;

    -- 3. 退回上一位领先者，再冻结新出价
    IF v_has_lead THEN
        UPDATE hxy.auction_bid SET status = 'OUTBID' WHERE bid_id = v_lead.bid_id;
        PERFORM hxy.post_transfer('BID_RELEASE', v_hold_acct, hxy.account_of('USER', v_lead.bidder_id),
                                  v_lead.amount_points, p_bid_id => v_lead.bid_id);
    END IF;
    INSERT INTO hxy.auction_bid (auction_id, bidder_id, amount_points, placed_at)
    VALUES (p_auction_id, p_bidder_id, p_amount, v_now)
    RETURNING bid_id INTO v_bid_id;
    PERFORM hxy.post_transfer('BID_HOLD', v_bidder_acct, v_hold_acct, p_amount, p_bid_id => v_bid_id);

    -- 4. 防狙击：最后一段时间内出价则顺延
    IF v_auction.ends_at - v_now < hxy.auction_snipe_window() THEN
        UPDATE hxy.auction
           SET ends_at = v_now + hxy.auction_snipe_window(), extension_count = extension_count + 1
         WHERE auction_id = p_auction_id;
    END IF;
    RETURN v_bid_id;
END $$;

-- =====================================================================
-- 结拍（定时任务）
-- =====================================================================

-- 结算一场已到期的拍卖：达到保留价则生成拍卖订单并把冻结转入托管，否则流拍并退回。返回最终状态。
CREATE OR REPLACE FUNCTION hxy.settle_auction(p_auction_id BIGINT) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
    v_auction hxy.auction%ROWTYPE;
    v_lead    hxy.auction_bid%ROWTYPE;
    v_now     TIMESTAMPTZ := clock_timestamp();
    v_order_id BIGINT;
BEGIN
    SELECT * INTO v_auction FROM hxy.auction WHERE auction_id = p_auction_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION '拍卖 % 不存在', p_auction_id; END IF;
    IF v_auction.status <> 'OPEN' OR v_now < v_auction.ends_at THEN
        RAISE EXCEPTION '拍卖 % 尚未到期或已结束', p_auction_id;
    END IF;
    PERFORM 1 FROM hxy.listing WHERE listing_id = v_auction.listing_id FOR UPDATE;
    SELECT * INTO v_lead FROM hxy.auction_bid
     WHERE auction_id = p_auction_id AND status = 'LEADING' FOR UPDATE;

    IF NOT FOUND THEN
        UPDATE hxy.auction SET status = 'UNSOLD', closed_at = v_now WHERE auction_id = p_auction_id;
        UPDATE hxy.listing SET status = 'OFF_SHELF' WHERE listing_id = v_auction.listing_id;
        RETURN 'UNSOLD';
    END IF;

    PERFORM account_id FROM hxy.point_account
     WHERE account_id IN (hxy.account_of('USER', v_lead.bidder_id), hxy.account_of('PLATFORM_AUCTION_HOLD'),
                          hxy.account_of('PLATFORM_ESCROW'))
     ORDER BY account_id FOR UPDATE;

    IF v_auction.reserve_price_points IS NOT NULL AND v_lead.amount_points < v_auction.reserve_price_points THEN
        UPDATE hxy.auction_bid SET status = 'RELEASED' WHERE bid_id = v_lead.bid_id;
        PERFORM hxy.post_transfer('BID_RELEASE', hxy.account_of('PLATFORM_AUCTION_HOLD'),
                                  hxy.account_of('USER', v_lead.bidder_id), v_lead.amount_points,
                                  p_bid_id => v_lead.bid_id);
        UPDATE hxy.auction SET status = 'UNSOLD', closed_at = v_now WHERE auction_id = p_auction_id;
        UPDATE hxy.listing SET status = 'OFF_SHELF' WHERE listing_id = v_auction.listing_id;
        RETURN 'UNSOLD';
    END IF;

    -- 成交：生成"已付款"的拍卖订单，冻结的出价转入托管，之后走一口价订单相同的履约流程
    INSERT INTO hxy.trade_order (listing_id, buyer_id, price_snapshot_points, status, origin, created_at, paid_at)
    VALUES (v_auction.listing_id, v_lead.bidder_id, v_lead.amount_points, 'PENDING_DELIVERY', 'AUCTION', v_now, v_now)
    RETURNING order_id INTO v_order_id;
    UPDATE hxy.listing SET status = 'TRADING' WHERE listing_id = v_auction.listing_id;
    PERFORM hxy.post_transfer('AUCTION_PAYMENT', hxy.account_of('PLATFORM_AUCTION_HOLD'),
                              hxy.account_of('PLATFORM_ESCROW'), v_lead.amount_points, p_order_id => v_order_id);
    UPDATE hxy.auction_bid SET status = 'WON' WHERE bid_id = v_lead.bid_id;
    UPDATE hxy.auction SET status = 'SOLD', order_id = v_order_id, closed_at = v_now WHERE auction_id = p_auction_id;
    RETURN 'SOLD';
END $$;

CREATE OR REPLACE FUNCTION hxy.close_due_auctions(p_limit INTEGER DEFAULT 100) RETURNS INTEGER
LANGUAGE plpgsql AS $$
DECLARE
    v_auction RECORD;
    v_count   INTEGER := 0;
BEGIN
    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1000 THEN
        RAISE EXCEPTION '每批处理量必须在 1 到 1000 之间';
    END IF;
    FOR v_auction IN
        SELECT auction_id FROM hxy.auction
         WHERE status = 'OPEN' AND ends_at <= clock_timestamp()
         ORDER BY ends_at, auction_id
         FOR UPDATE SKIP LOCKED LIMIT p_limit
    LOOP
        PERFORM hxy.settle_auction(v_auction.auction_id);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END $$;

-- =====================================================================
-- 视图
-- =====================================================================

-- 拍卖卡片 / 详情。阶段由时间推出：UPCOMING 未开始 / LIVE 进行中 / CLOSING 已到期待结拍 / SOLD / UNSOLD / CANCELED。
-- 保留价本身不公开，只公开"是否设有保留价、当前是否达到"。
CREATE OR REPLACE VIEW hxy.v_auction_card AS
SELECT a.auction_id, a.listing_id, l.title, l.description, l.condition_level,
       l.original_price_points, l.image_url, l.category_id, c.name AS category_name,
       l.seller_id, u.display_name AS seller_name, r.reputation AS seller_reputation,
       a.start_price_points, a.min_increment_points,
       a.reserve_price_points IS NOT NULL AS has_reserve,
       COALESCE(a.reserve_price_points IS NULL OR lb.amount_points >= a.reserve_price_points, FALSE) AS reserve_met,
       a.starts_at, a.original_ends_at, a.ends_at, a.extension_count,
       a.status, a.order_id, a.created_at, a.closed_at,
       CASE WHEN a.status <> 'OPEN' THEN a.status
            WHEN clock_timestamp() < a.starts_at THEN 'UPCOMING'
            WHEN clock_timestamp() < a.ends_at THEN 'LIVE'
            ELSE 'CLOSING' END AS phase,
       lb.bid_id AS leading_bid_id, lb.amount_points AS current_price_points,
       lb.bidder_id AS leading_bidder_id, lu.display_name AS leading_bidder_name,
       CASE WHEN lb.bid_id IS NULL THEN a.start_price_points
            ELSE lb.amount_points + a.min_increment_points END AS next_min_bid_points,
       (SELECT COUNT(*) FROM hxy.auction_bid b WHERE b.auction_id = a.auction_id) AS bid_count,
       (SELECT COUNT(DISTINCT b.bidder_id) FROM hxy.auction_bid b WHERE b.auction_id = a.auction_id) AS bidder_count
  FROM hxy.auction a
  JOIN hxy.listing l ON l.listing_id = a.listing_id
  JOIN hxy.category c ON c.category_id = l.category_id
  JOIN hxy.app_user u ON u.user_id = l.seller_id
  JOIN hxy.v_seller_reputation r ON r.user_id = l.seller_id
  LEFT JOIN hxy.auction_bid lb ON lb.auction_id = a.auction_id AND lb.status IN ('LEADING', 'WON')
  LEFT JOIN hxy.app_user lu ON lu.user_id = lb.bidder_id;

-- 出价记录（带出价人昵称）。
CREATE OR REPLACE VIEW hxy.v_auction_bids AS
SELECT b.bid_id, b.auction_id, b.bidder_id, u.display_name AS bidder_name,
       b.amount_points, b.placed_at, b.status
  FROM hxy.auction_bid b
  JOIN hxy.app_user u ON u.user_id = b.bidder_id;
