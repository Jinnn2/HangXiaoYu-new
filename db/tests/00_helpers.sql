-- 测试辅助函数：装在测试模板库的 hxy_test schema，不进入正式库。
CREATE SCHEMA hxy_test;

-- 断言条件成立。
CREATE FUNCTION hxy_test.ok(p_cond BOOLEAN, p_msg TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    IF p_cond IS NOT TRUE THEN
        RAISE EXCEPTION 'FAIL: %', p_msg;
    END IF;
    RAISE NOTICE 'ok - %', p_msg;
END $$;

-- 断言一段 SQL 会失败，且错误信息包含指定文字；失败造成的修改会被回滚（子事务）。
CREATE FUNCTION hxy_test.fails(p_sql TEXT, p_expect TEXT, p_msg TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        IF position(p_expect IN SQLERRM) = 0 THEN
            RAISE EXCEPTION 'FAIL: % —— 错误信息不符：%', p_msg, SQLERRM;
        END IF;
        RAISE NOTICE 'ok - % (%)', p_msg, SQLERRM;
        RETURN;
    END;
    RAISE EXCEPTION 'FAIL: % —— 预期失败但执行成功', p_msg;
END $$;

-- 对账：全部账户余额和为 0，每个账户余额等于其流水之和，每个平台账户余额等于其业务义务。
CREATE FUNCTION hxy_test.books_balanced() RETURNS BOOLEAN
LANGUAGE sql AS $$
    SELECT balance_sum = 0 AND mismatched_accounts = 0
           AND NOT EXISTS (SELECT 1 FROM hxy.v_platform_reconciliation WHERE diff_points <> 0)
      FROM hxy.v_platform_stats;
$$;

CREATE FUNCTION hxy_test.balance(p_user BIGINT) RETURNS BIGINT
LANGUAGE sql AS $$
    SELECT balance_points FROM hxy.point_account WHERE user_id = p_user AND owner_type = 'USER';
$$;

-- 测试中模拟"时间已过去"：临时关闭订单状态机触发器后修改时间字段。
CREATE FUNCTION hxy_test.shift_order_times(p_order BIGINT, p_by INTERVAL) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    ALTER TABLE hxy.trade_order DISABLE TRIGGER order_state_machine;
    UPDATE hxy.trade_order
       SET created_at = created_at - p_by,
           payment_deadline_at = payment_deadline_at - p_by,
           paid_at = paid_at - p_by,
           delivered_at = delivered_at - p_by,
           auto_complete_at = auto_complete_at - p_by,
           canceled_at = canceled_at - p_by
     WHERE order_id = p_order;
    ALTER TABLE hxy.trade_order ENABLE TRIGGER order_state_machine;
END $$;

CREATE FUNCTION hxy_test.new_user(p_no TEXT, p_points BIGINT DEFAULT 500) RETURNS BIGINT
LANGUAGE sql AS $$
    SELECT hxy.register_user(p_no, '测试' || p_no, 'secret123', p_points);
$$;

-- 构造一次转移并立即触发提交时检查（SET CONSTRAINTS ALL IMMEDIATE），供 hxy_test.fails 使用。
-- p_legs 为 {{account_id, delta}, ...}；先写流水再立即检查，因此报出的是记账规则错误而不是余额约束错误。
CREATE FUNCTION hxy_test.try_transfer(p_event TEXT, p_order BIGINT, p_legs BIGINT[]) RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    v_id BIGINT;
    i    INTEGER;
BEGIN
    INSERT INTO hxy.point_transfer (event_type, occurred_at, order_id)
    VALUES (p_event, clock_timestamp(), p_order) RETURNING transfer_id INTO v_id;
    FOR i IN 1 .. array_length(p_legs, 1) LOOP
        INSERT INTO hxy.balance_ledger (transfer_id, account_id, delta_points)
        VALUES (v_id, p_legs[i][1], p_legs[i][2]);
    END LOOP;
    SET CONSTRAINTS ALL IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    FOR i IN 1 .. array_length(p_legs, 1) LOOP
        UPDATE hxy.point_account SET balance_points = balance_points + p_legs[i][2]
         WHERE account_id = p_legs[i][1];
    END LOOP;
END $$;

CREATE FUNCTION hxy_test.acct(p_owner TEXT, p_user BIGINT DEFAULT NULL) RETURNS BIGINT
LANGUAGE sql AS $$
    SELECT account_id FROM hxy.point_account
     WHERE owner_type = p_owner AND user_id IS NOT DISTINCT FROM p_user;
$$;

-- 测试中模拟"拍卖时间已过去"：临时关闭拍卖状态机，把开始、原定结束、当前结束时间整体提前。
CREATE FUNCTION hxy_test.shift_auction_times(p_auction BIGINT, p_by INTERVAL) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    ALTER TABLE hxy.auction DISABLE TRIGGER auction_state_machine;
    UPDATE hxy.auction
       SET starts_at = starts_at - p_by, original_ends_at = original_ends_at - p_by,
           ends_at = ends_at - p_by, created_at = created_at - p_by
     WHERE auction_id = p_auction;
    ALTER TABLE hxy.auction ENABLE TRIGGER auction_state_machine;
END $$;

INSERT INTO hxy.category (name) VALUES ('测试分类A'), ('测试分类B');
SELECT hxy.register_user('admin', '管理员', 'secret123', 0, 'ADMIN');

-- 期货：保证金账户余额、某合约的净持仓。
CREATE FUNCTION hxy_test.margin(p_user BIGINT) RETURNS BIGINT
LANGUAGE sql AS $$
    SELECT COALESCE((SELECT balance_points FROM hxy.point_account WHERE user_id = p_user AND owner_type = 'USER_MARGIN'), 0);
$$;

CREATE FUNCTION hxy_test.net(p_user BIGINT, p_contract INTEGER) RETURNS INTEGER
LANGUAGE sql AS $$
    SELECT COALESCE((SELECT net_qty FROM hxy.ex_position WHERE user_id = p_user AND contract_id = p_contract), 0);
$$;
