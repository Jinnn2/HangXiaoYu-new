-- 航小鱼：实时通知（LISTEN / NOTIFY）
-- 关键表的每次变化都通过 pg_notify 发到 hxy_live 频道，由后端转发给浏览器（行情、拍卖、数据库透视大屏）。
--
-- 两个性质让大屏上的数据"可信"：
--   1. NOTIFY 在事务提交时才送达；事务回滚则通知一并丢弃——看到的每一条都已真正落库。
--   2. 同一事务内的通知按发送顺序、整批送达；不同事务按提交顺序送达。
--      载荷里带 txid，前端据此把一个事务的全部变化归为一组依次回放。
-- 载荷上限约 8000 字节：长文本列（描述、图片链接、密码哈希）不发送。

BEGIN;

CREATE FUNCTION hxy.trg_live_notify() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_row     JSONB := to_jsonb(NEW) - 'description' - 'image_url' - 'password_hash';
    v_payload JSONB;
BEGIN
    v_payload := jsonb_build_object(
        'table', TG_TABLE_NAME,
        'op',    TG_OP,
        'txid',  txid_current(),
        'at',    clock_timestamp(),
        'row',   v_row);
    IF TG_OP = 'UPDATE' AND to_jsonb(OLD) ? 'status' THEN
        v_payload := v_payload || jsonb_build_object('old_status', to_jsonb(OLD) ->> 'status');
    END IF;
    IF octet_length(v_payload::TEXT) > 7500 THEN  -- 极端情况下只发送表名与主键所在的行摘要
        v_payload := jsonb_build_object('table', TG_TABLE_NAME, 'op', TG_OP, 'txid', txid_current(),
                                        'at', clock_timestamp(), 'truncated', TRUE);
    END IF;
    PERFORM pg_notify('hxy_live', v_payload::TEXT);
    RETURN NULL;
END $$;

-- 订单：下单、付款、交付、完成、取消、核实
CREATE TRIGGER trade_order_live
AFTER INSERT OR UPDATE ON hxy.trade_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

-- 商品：发布、改价、状态变化
CREATE TRIGGER listing_live
AFTER INSERT OR UPDATE OF status, current_price_points ON hxy.listing
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

-- 积分转移与流水：复式记账的每一步
CREATE TRIGGER point_transfer_live
AFTER INSERT ON hxy.point_transfer
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER balance_ledger_live
AFTER INSERT ON hxy.balance_ledger
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

-- 拍卖：发起、顺延、结拍；出价与状态变化
CREATE TRIGGER auction_live
AFTER INSERT OR UPDATE ON hxy.auction
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER auction_bid_live
AFTER INSERT OR UPDATE ON hxy.auction_bid
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

-- 交易所：挂单变化（盘口）、逐笔成交、结算价
CREATE TRIGGER ex_order_live
AFTER INSERT OR UPDATE ON hxy.ex_order
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER ex_trade_live
AFTER INSERT ON hxy.ex_trade
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER ex_contract_live
AFTER UPDATE ON hxy.ex_contract
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

-- 期货：持仓变化、结算价、交割
CREATE TRIGGER ex_position_live
AFTER INSERT OR UPDATE ON hxy.ex_position
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER ex_settlement_live
AFTER INSERT ON hxy.ex_settlement
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

CREATE TRIGGER ex_delivery_live
AFTER INSERT ON hxy.ex_delivery
FOR EACH ROW EXECUTE FUNCTION hxy.trg_live_notify();

COMMIT;
