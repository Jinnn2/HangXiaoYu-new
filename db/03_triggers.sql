-- 航小鱼：触发器
-- 触发器负责"无论谁写入都必须成立"的规则；业务流程本身写在 04~07 的存储过程（函数）里。

BEGIN;

-- =====================================================================
-- T1 新用户自动开设积分账户
-- =====================================================================
CREATE FUNCTION hxy.trg_user_open_account() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO hxy.point_account (owner_type, user_id, balance_points)
    VALUES ('USER', NEW.user_id, 0);
    RETURN NULL;
END $$;

CREATE TRIGGER user_open_account
AFTER INSERT ON hxy.app_user
FOR EACH ROW EXECUTE FUNCTION hxy.trg_user_open_account();

-- =====================================================================
-- T2 商品：维护 updated_at；卖家归属不可更改
-- =====================================================================
CREATE FUNCTION hxy.trg_listing_before_update() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.seller_id <> OLD.seller_id THEN
        RAISE EXCEPTION '商品的卖家归属不可修改' USING ERRCODE = '23514';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;

CREATE TRIGGER listing_before_update
BEFORE UPDATE ON hxy.listing
FOR EACH ROW EXECUTE FUNCTION hxy.trg_listing_before_update();

-- =====================================================================
-- T3 价格历史：商品发布写 INITIAL，改价写 REPRICE（唯一写入路径）
-- =====================================================================
CREATE FUNCTION hxy.trg_listing_price_history() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO hxy.price_history (listing_id, price_points, change_type, changed_at)
        VALUES (NEW.listing_id, NEW.current_price_points, 'INITIAL', NEW.created_at);
    ELSE
        INSERT INTO hxy.price_history (listing_id, price_points, change_type, changed_at)
        VALUES (NEW.listing_id, NEW.current_price_points, 'REPRICE', NEW.updated_at);
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER listing_initial_price
AFTER INSERT ON hxy.listing
FOR EACH ROW EXECUTE FUNCTION hxy.trg_listing_price_history();

CREATE TRIGGER listing_reprice_history
AFTER UPDATE OF current_price_points ON hxy.listing
FOR EACH ROW WHEN (NEW.current_price_points IS DISTINCT FROM OLD.current_price_points)
EXECUTE FUNCTION hxy.trg_listing_price_history();

-- 价格历史只追加：不可修改；只有在所属商品已被删除（级联）时才允许删除。
CREATE FUNCTION hxy.trg_price_history_guard() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION '价格历史不可修改' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM hxy.listing WHERE listing_id = OLD.listing_id) THEN
        RAISE EXCEPTION '价格历史不可单独删除' USING ERRCODE = '23514';
    END IF;
    RETURN OLD;
END $$;

CREATE TRIGGER price_history_guard
BEFORE UPDATE OR DELETE ON hxy.price_history
FOR EACH ROW EXECUTE FUNCTION hxy.trg_price_history_guard();

-- =====================================================================
-- T4 订单：快照字段不可改；状态只能按状态机转换；终态订单不可再修改
-- =====================================================================
CREATE FUNCTION hxy.trg_order_state_machine() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.listing_id <> OLD.listing_id OR NEW.buyer_id <> OLD.buyer_id
       OR NEW.price_snapshot_points <> OLD.price_snapshot_points
       OR NEW.origin <> OLD.origin
       OR NEW.created_at <> OLD.created_at
       OR NEW.payment_deadline_at IS DISTINCT FROM OLD.payment_deadline_at THEN
        RAISE EXCEPTION '订单 % 的商品、买家、价格快照、来源和时间期限不可修改', OLD.order_id
            USING ERRCODE = '23514';
    END IF;
    IF OLD.status IN ('COMPLETED', 'CANCELED', 'PAYMENT_EXPIRED') THEN
        RAISE EXCEPTION '订单 % 已结束（%），不可再修改', OLD.order_id, OLD.status
            USING ERRCODE = '23514';
    END IF;
    IF NEW.status <> OLD.status AND NOT (
           (OLD.status = 'PENDING_PAYMENT'  AND NEW.status IN ('PENDING_DELIVERY', 'CANCELED', 'PAYMENT_EXPIRED'))
        OR (OLD.status = 'PENDING_DELIVERY' AND NEW.status IN ('PENDING_RECEIPT', 'UNDER_REVIEW'))
        OR (OLD.status = 'PENDING_RECEIPT'  AND NEW.status IN ('COMPLETED', 'UNDER_REVIEW'))
        OR (OLD.status = 'UNDER_REVIEW'     AND NEW.status IN ('CANCELED', 'PENDING_DELIVERY', 'PENDING_RECEIPT'))
    ) THEN
        RAISE EXCEPTION '订单 % 不允许从 % 变为 %', OLD.order_id, OLD.status, NEW.status
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER order_state_machine
BEFORE UPDATE ON hxy.trade_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_order_state_machine();

CREATE FUNCTION hxy.trg_reject_delete() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% 记录需保留用于审计，不可删除', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;

CREATE TRIGGER order_no_delete
BEFORE DELETE ON hxy.trade_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

-- =====================================================================
-- T5 复式记账完整性（提交时检查），分两层：
--   通用不变量：流水条数在事件允许范围内、合计为 0（每条 ≠ 0、同一转移内账户不重复由表约束保证）；
--   形状规则：每条流水的账户类型与方向必须出现在 transfer_rule 中，用户账户须是规则要求的买家 / 卖家，
--             金额须符合事件的 amount_rule。规则是数据，新增事件只需插入规则行。
-- =====================================================================

-- 转移的业务引用必须与事件类型的 ref_kind 一致（排他弧，插入时立即检查）。
CREATE FUNCTION hxy.trg_transfer_ref_shape() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_kind TEXT;
BEGIN
    SELECT ref_kind INTO v_kind FROM hxy.transfer_event_type WHERE event_type = NEW.event_type;
    IF NOT FOUND THEN
        RETURN NEW;  -- 未知事件类型交给外键约束报错
    END IF;
    -- 至多一个引用非空由 CHECK point_transfer_one_ref 保证，这里只需检查"该有的那一个"在不在
    IF (v_kind = 'NONE' AND num_nonnulls(NEW.order_id, NEW.bid_id, NEW.ex_order_id, NEW.settlement_id, NEW.delivery_id) <> 0)
       OR (v_kind = 'ORDER' AND NEW.order_id IS NULL)
       OR (v_kind = 'BID' AND NEW.bid_id IS NULL)
       OR (v_kind = 'EX_ORDER' AND NEW.ex_order_id IS NULL)
       OR (v_kind = 'SETTLEMENT' AND NEW.settlement_id IS NULL)
       OR (v_kind = 'DELIVERY' AND NEW.delivery_id IS NULL) THEN
        RAISE EXCEPTION '% 类转移的业务引用不正确（应引用：%）', NEW.event_type, v_kind
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER transfer_ref_shape
BEFORE INSERT ON hxy.point_transfer
FOR EACH ROW EXECUTE FUNCTION hxy.trg_transfer_ref_shape();

CREATE FUNCTION hxy.trg_assert_transfer_complete() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_id         BIGINT := NEW.transfer_id;
    v_t          RECORD;
    v_rows       INTEGER;
    v_sum        BIGINT;
    v_bad_shape  INTEGER;
    v_bad_amount INTEGER;
    v_inflow     BIGINT;
    v_self_users INTEGER;
BEGIN
    SELECT t.event_type, e.min_legs, e.max_legs, e.amount_rule, e.order_origin,
           o.origin, o.price_snapshot_points AS price, o.buyer_id, l.seller_id,
           bid.bidder_id, bid.amount_points AS bid_amount,
           xo.user_id AS trader_id, xo.qty::BIGINT * xo.price AS hold_amount
      INTO v_t
      FROM hxy.point_transfer t
      JOIN hxy.transfer_event_type e ON e.event_type = t.event_type
      LEFT JOIN hxy.trade_order o ON o.order_id = t.order_id
      LEFT JOIN hxy.listing l ON l.listing_id = o.listing_id
      LEFT JOIN hxy.auction_bid bid ON bid.bid_id = t.bid_id
      LEFT JOIN hxy.ex_order xo ON xo.ex_order_id = t.ex_order_id
     WHERE t.transfer_id = v_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION '流水引用的转移 % 不存在', v_id USING ERRCODE = '23514';
    END IF;
    IF v_t.order_origin IS NOT NULL AND v_t.origin IS DISTINCT FROM v_t.order_origin THEN
        RAISE EXCEPTION '转移 %（%）只能用于来源为 % 的订单', v_id, v_t.event_type, v_t.order_origin
            USING ERRCODE = '23514';
    END IF;

    SELECT COUNT(*),
           COALESCE(SUM(b.delta_points), 0),
           COUNT(*) FILTER (WHERE r.event_type IS NULL
                               OR (r.party = 'BUYER'  AND a.user_id IS DISTINCT FROM v_t.buyer_id)
                               OR (r.party = 'SELLER' AND a.user_id IS DISTINCT FROM v_t.seller_id)
                               OR (r.party = 'BIDDER' AND a.user_id IS DISTINCT FROM v_t.bidder_id)
                               OR (r.party = 'TRADER' AND a.user_id IS DISTINCT FROM v_t.trader_id)),
           COUNT(*) FILTER (WHERE (v_t.amount_rule = 'ORDER_PRICE'
                                   AND abs(b.delta_points) IS DISTINCT FROM v_t.price)
                               OR (v_t.amount_rule = 'BID_AMOUNT'
                                   AND abs(b.delta_points) IS DISTINCT FROM v_t.bid_amount)
                               OR (v_t.amount_rule = 'EX_ORDER_HOLD'
                                   AND abs(b.delta_points) IS DISTINCT FROM v_t.hold_amount)),
           COALESCE(SUM(b.delta_points) FILTER (WHERE b.delta_points > 0), 0),
           COUNT(DISTINCT a.user_id) FILTER (WHERE r.party = 'SELF')
      INTO v_rows, v_sum, v_bad_shape, v_bad_amount, v_inflow, v_self_users
      FROM hxy.balance_ledger b
      JOIN hxy.point_account a ON a.account_id = b.account_id
      LEFT JOIN hxy.transfer_rule r
             ON r.event_type = v_t.event_type
            AND r.owner_type = a.owner_type
            AND r.direction = sign(b.delta_points)
     WHERE b.transfer_id = v_id;

    IF v_rows < v_t.min_legs OR v_rows > v_t.max_legs THEN
        RAISE EXCEPTION '转移 %（%）的流水不完整：应有 %~% 条，实际 % 条',
            v_id, v_t.event_type, v_t.min_legs, v_t.max_legs, v_rows USING ERRCODE = '23514';
    END IF;
    IF v_sum <> 0 THEN
        RAISE EXCEPTION '转移 %（%）的流水合计为 %，复式记账要求合计为 0', v_id, v_t.event_type, v_sum
            USING ERRCODE = '23514';
    END IF;
    IF v_bad_shape > 0 THEN
        RAISE EXCEPTION '转移 %（%）有 % 条流水的账户或方向不符合记账规则', v_id, v_t.event_type, v_bad_shape
            USING ERRCODE = '23514';
    END IF;
    IF v_self_users > 1 THEN
        RAISE EXCEPTION '转移 %（%）只能在同一用户的账户之间进行', v_id, v_t.event_type USING ERRCODE = '23514';
    END IF;
    IF v_t.amount_rule = 'ORDER_INFLOW' AND v_inflow IS DISTINCT FROM v_t.price THEN
        RAISE EXCEPTION '转移 %（%）的转入合计 % 与订单价格快照 % 不一致', v_id, v_t.event_type, v_inflow, v_t.price
            USING ERRCODE = '23514';
    END IF;
    IF v_bad_amount > 0 THEN
        RAISE EXCEPTION '转移 %（%）的金额与%不一致', v_id, v_t.event_type,
            CASE v_t.amount_rule WHEN 'BID_AMOUNT' THEN '出价金额' WHEN 'EX_ORDER_HOLD' THEN '挂单数量 × 限价' ELSE '订单价格快照' END
            USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER transfer_complete_on_event
AFTER INSERT ON hxy.point_transfer
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION hxy.trg_assert_transfer_complete();

CREATE CONSTRAINT TRIGGER transfer_complete_on_ledger
AFTER INSERT ON hxy.balance_ledger
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION hxy.trg_assert_transfer_complete();

-- 已记账的转移与流水只追加，不可修改或删除。
CREATE FUNCTION hxy.trg_reject_accounting_rewrite() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '已记账的 % 记录不可修改或删除', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;

CREATE TRIGGER transfer_append_only
BEFORE UPDATE OR DELETE ON hxy.point_transfer
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

CREATE TRIGGER ledger_append_only
BEFORE UPDATE OR DELETE ON hxy.balance_ledger
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

CREATE TRIGGER score_event_append_only
BEFORE UPDATE OR DELETE ON hxy.score_event
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

-- =====================================================================
-- T7 拍卖：规则字段不可改，结束时间只能推迟，状态只能 OPEN → SOLD / UNSOLD / CANCELED
-- =====================================================================
CREATE FUNCTION hxy.trg_auction_state_machine() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.listing_id <> OLD.listing_id
       OR NEW.start_price_points <> OLD.start_price_points
       OR NEW.min_increment_points <> OLD.min_increment_points
       OR NEW.reserve_price_points IS DISTINCT FROM OLD.reserve_price_points
       OR NEW.starts_at <> OLD.starts_at
       OR NEW.original_ends_at <> OLD.original_ends_at
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION '拍卖 % 的商品、价格规则和起止时间不可修改', OLD.auction_id USING ERRCODE = '23514';
    END IF;
    IF OLD.status <> 'OPEN' THEN
        RAISE EXCEPTION '拍卖 % 已结束（%），不可再修改', OLD.auction_id, OLD.status USING ERRCODE = '23514';
    END IF;
    IF NEW.ends_at < OLD.ends_at THEN
        RAISE EXCEPTION '拍卖 % 的结束时间只能推迟', OLD.auction_id USING ERRCODE = '23514';
    END IF;
    IF NEW.status NOT IN ('OPEN', 'SOLD', 'UNSOLD', 'CANCELED') THEN
        RAISE EXCEPTION '拍卖 % 不允许变为 %', OLD.auction_id, NEW.status USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER auction_state_machine
BEFORE UPDATE ON hxy.auction
FOR EACH ROW EXECUTE FUNCTION hxy.trg_auction_state_machine();

CREATE TRIGGER auction_no_delete
BEFORE DELETE ON hxy.auction
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

-- 出价写入时的不变量（与 place_bid 中的检查重复，作为"无论谁写入都成立"的兜底）：
-- 拍卖开放且在出价时段内；金额不低于起拍价，且比此前最高出价至少高一个加价幅度。
CREATE FUNCTION hxy.trg_auction_bid_insert() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_auction hxy.auction%ROWTYPE;
    v_max     BIGINT;
BEGIN
    SELECT * INTO v_auction FROM hxy.auction WHERE auction_id = NEW.auction_id;
    IF NOT FOUND THEN
        RETURN NEW;  -- 交给外键报错
    END IF;
    IF v_auction.status <> 'OPEN' OR NEW.placed_at < v_auction.starts_at OR NEW.placed_at >= v_auction.ends_at THEN
        RAISE EXCEPTION '拍卖 % 不在出价时段内', NEW.auction_id USING ERRCODE = '23514';
    END IF;
    IF NEW.status <> 'LEADING' THEN
        RAISE EXCEPTION '新出价必须是领先出价' USING ERRCODE = '23514';
    END IF;
    SELECT max(amount_points) INTO v_max FROM hxy.auction_bid WHERE auction_id = NEW.auction_id;
    IF NEW.amount_points < COALESCE(v_max + v_auction.min_increment_points, v_auction.start_price_points) THEN
        RAISE EXCEPTION '出价 % 低于最低可出价 %', NEW.amount_points,
            COALESCE(v_max + v_auction.min_increment_points, v_auction.start_price_points) USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER auction_bid_insert
BEFORE INSERT ON hxy.auction_bid
FOR EACH ROW EXECUTE FUNCTION hxy.trg_auction_bid_insert();

-- 出价只追加：金额、出价人、时间不可改；状态只能 LEADING → OUTBID / WON / RELEASED。
CREATE FUNCTION hxy.trg_auction_bid_state_machine() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.auction_id <> OLD.auction_id OR NEW.bidder_id <> OLD.bidder_id
       OR NEW.amount_points <> OLD.amount_points OR NEW.placed_at <> OLD.placed_at THEN
        RAISE EXCEPTION '出价 % 的拍卖、出价人、金额和时间不可修改', OLD.bid_id USING ERRCODE = '23514';
    END IF;
    IF NEW.status <> OLD.status AND NOT (OLD.status = 'LEADING' AND NEW.status IN ('OUTBID', 'WON', 'RELEASED')) THEN
        RAISE EXCEPTION '出价 % 不允许从 % 变为 %', OLD.bid_id, OLD.status, NEW.status USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER auction_bid_state_machine
BEFORE UPDATE ON hxy.auction_bid
FOR EACH ROW EXECUTE FUNCTION hxy.trg_auction_bid_state_machine();

CREATE TRIGGER auction_bid_no_delete
BEFORE DELETE ON hxy.auction_bid
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

-- =====================================================================
-- T8 交易所：合约标识不可改；挂单只允许成交量增加和状态前进；成交只追加且价格、方向必须匹配
-- =====================================================================
CREATE FUNCTION hxy.trg_ex_contract_guard() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.product_id <> OLD.product_id OR NEW.kind <> OLD.kind OR NEW.symbol <> OLD.symbol
       OR NEW.delivery_at IS DISTINCT FROM OLD.delivery_at OR NEW.last_trade_at IS DISTINCT FROM OLD.last_trade_at
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION '合约 % 的品种、类型、代码和交割日不可修改', OLD.symbol USING ERRCODE = '23514';
    END IF;
    IF OLD.status = 'DELIVERED' THEN
        RAISE EXCEPTION '合约 % 已交割完毕，不可修改', OLD.symbol USING ERRCODE = '23514';
    END IF;
    -- 状态只能前进：交易中 ⇄ 暂停 → 到期（停止交易）→ 已交割
    IF NEW.status <> OLD.status AND NOT (
           (OLD.status IN ('TRADING', 'HALTED') AND NEW.status IN ('TRADING', 'HALTED', 'EXPIRED'))
        OR (OLD.status = 'EXPIRED' AND NEW.status = 'DELIVERED')) THEN
        RAISE EXCEPTION '合约 % 不能从 % 变为 %', OLD.symbol, OLD.status, NEW.status USING ERRCODE = '23514';
    END IF;
    IF NEW.status IN ('EXPIRED', 'DELIVERED') AND OLD.kind = 'SPOT' THEN
        RAISE EXCEPTION '现货合约没有到期与交割' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER ex_contract_guard
BEFORE UPDATE ON hxy.ex_contract
FOR EACH ROW EXECUTE FUNCTION hxy.trg_ex_contract_guard();

CREATE TRIGGER ex_contract_no_delete
BEFORE DELETE ON hxy.ex_contract
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

CREATE FUNCTION hxy.trg_ex_order_state_machine() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.contract_id <> OLD.contract_id OR NEW.user_id <> OLD.user_id OR NEW.side <> OLD.side
       OR NEW.order_type <> OLD.order_type OR NEW.price <> OLD.price OR NEW.qty <> OLD.qty
       OR NEW.source <> OLD.source OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION '挂单 % 的合约、用户、方向、价格和数量不可修改', OLD.ex_order_id USING ERRCODE = '23514';
    END IF;
    IF OLD.status IN ('FILLED', 'CANCELED') THEN
        RAISE EXCEPTION '挂单 % 已结束（%），不可再修改', OLD.ex_order_id, OLD.status USING ERRCODE = '23514';
    END IF;
    IF NEW.filled_qty < OLD.filled_qty THEN
        RAISE EXCEPTION '挂单 % 的成交量只能增加', OLD.ex_order_id USING ERRCODE = '23514';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;

CREATE TRIGGER ex_order_state_machine
BEFORE UPDATE ON hxy.ex_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_ex_order_state_machine();

CREATE TRIGGER ex_order_no_delete
BEFORE DELETE ON hxy.ex_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

-- 成交写入时的不变量：同一合约的一买一卖；不同用户（防自成交）；卖价 ≤ 成交价 ≤ 买价；
-- 现货成交必须生成实物订单，期货成交不生成（到期交割时才生成）。
CREATE FUNCTION hxy.trg_ex_trade_insert() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    b hxy.ex_order%ROWTYPE;
    s hxy.ex_order%ROWTYPE;
BEGIN
    SELECT * INTO b FROM hxy.ex_order WHERE ex_order_id = NEW.buy_order_id;
    SELECT * INTO s FROM hxy.ex_order WHERE ex_order_id = NEW.sell_order_id;
    IF b.side IS DISTINCT FROM 'BUY' OR s.side IS DISTINCT FROM 'SELL' THEN
        RAISE EXCEPTION '成交必须由一张买单和一张卖单组成' USING ERRCODE = '23514';
    END IF;
    IF b.contract_id <> NEW.contract_id OR s.contract_id <> NEW.contract_id THEN
        RAISE EXCEPTION '成交双方的挂单必须属于同一合约' USING ERRCODE = '23514';
    END IF;
    IF b.user_id = s.user_id THEN
        RAISE EXCEPTION '同一用户的买单和卖单不能成交（防自成交）' USING ERRCODE = '23514';
    END IF;
    IF NEW.price > b.price OR NEW.price < s.price THEN
        RAISE EXCEPTION '成交价 % 不在 [卖价 %, 买价 %] 之间', NEW.price, s.price, b.price USING ERRCODE = '23514';
    END IF;
    IF ((SELECT kind FROM hxy.ex_contract WHERE contract_id = NEW.contract_id) = 'SPOT') IS DISTINCT FROM (NEW.order_id IS NOT NULL) THEN
        RAISE EXCEPTION '现货成交必须对应一张实物订单，期货成交不能对应订单' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER ex_trade_insert
BEFORE INSERT ON hxy.ex_trade
FOR EACH ROW EXECUTE FUNCTION hxy.trg_ex_trade_insert();

CREATE TRIGGER ex_trade_append_only
BEFORE UPDATE OR DELETE ON hxy.ex_trade
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

CREATE TRIGGER ex_settlement_append_only
BEFORE UPDATE OR DELETE ON hxy.ex_settlement
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

-- =====================================================================
-- T9 期货：持仓只属于期货合约；多空守恒（每个合约 SUM(net_qty) = 0，提交时检查）；交割记录只追加
-- =====================================================================
CREATE FUNCTION hxy.trg_ex_position_guard() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND (NEW.user_id <> OLD.user_id OR NEW.contract_id <> OLD.contract_id) THEN
        RAISE EXCEPTION '持仓的用户与合约不可修改' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'INSERT' AND (SELECT kind FROM hxy.ex_contract WHERE contract_id = NEW.contract_id) <> 'FUTURES' THEN
        RAISE EXCEPTION '只有期货合约才有持仓' USING ERRCODE = '23514';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;

CREATE TRIGGER ex_position_guard
BEFORE INSERT OR UPDATE ON hxy.ex_position
FOR EACH ROW EXECUTE FUNCTION hxy.trg_ex_position_guard();

CREATE TRIGGER ex_position_no_delete
BEFORE DELETE ON hxy.ex_position
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_delete();

-- 多空守恒：每成交一手，必有一方多一手、另一方空一手。一次撮合会先后改动双方的持仓，
-- 中间状态不守恒，所以与复式记账一样推迟到提交时检查。
CREATE FUNCTION hxy.trg_assert_open_interest_balanced() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_sum BIGINT;
BEGIN
    SELECT COALESCE(SUM(net_qty), 0) INTO v_sum FROM hxy.ex_position WHERE contract_id = NEW.contract_id;
    IF v_sum <> 0 THEN
        RAISE EXCEPTION '合约 % 的多空持仓不守恒：净持仓合计为 %', NEW.contract_id, v_sum USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER ex_position_balanced
AFTER INSERT OR UPDATE ON hxy.ex_position
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION hxy.trg_assert_open_interest_balanced();

CREATE TRIGGER ex_delivery_append_only
BEFORE UPDATE OR DELETE ON hxy.ex_delivery
FOR EACH ROW EXECUTE FUNCTION hxy.trg_reject_accounting_rewrite();

COMMIT;
