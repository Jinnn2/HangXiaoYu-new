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
    IF (v_kind = 'NONE' AND num_nonnulls(NEW.order_id) <> 0)
       OR (v_kind = 'ORDER' AND NEW.order_id IS NULL) THEN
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
BEGIN
    SELECT t.event_type, e.min_legs, e.max_legs, e.amount_rule,
           o.price_snapshot_points AS price, o.buyer_id, l.seller_id
      INTO v_t
      FROM hxy.point_transfer t
      JOIN hxy.transfer_event_type e ON e.event_type = t.event_type
      LEFT JOIN hxy.trade_order o ON o.order_id = t.order_id
      LEFT JOIN hxy.listing l ON l.listing_id = o.listing_id
     WHERE t.transfer_id = v_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION '流水引用的转移 % 不存在', v_id USING ERRCODE = '23514';
    END IF;

    SELECT COUNT(*),
           COALESCE(SUM(b.delta_points), 0),
           COUNT(*) FILTER (WHERE r.event_type IS NULL
                               OR (r.party = 'BUYER'  AND a.user_id IS DISTINCT FROM v_t.buyer_id)
                               OR (r.party = 'SELLER' AND a.user_id IS DISTINCT FROM v_t.seller_id)),
           COUNT(*) FILTER (WHERE v_t.amount_rule = 'ORDER_PRICE'
                              AND abs(b.delta_points) IS DISTINCT FROM v_t.price)
      INTO v_rows, v_sum, v_bad_shape, v_bad_amount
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
    IF v_bad_amount > 0 THEN
        RAISE EXCEPTION '转移 %（%）的金额与订单价格快照不一致', v_id, v_t.event_type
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

COMMIT;
