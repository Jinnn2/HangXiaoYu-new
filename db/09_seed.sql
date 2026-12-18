-- 航小鱼：演示数据。只在新建的演示库执行一次。
-- 全部通过存储过程写入，因此账户、流水、价格历史、评分都与真实操作一致。
-- 演示账号密码均为 123456；管理员学号 admin。

BEGIN;

INSERT INTO hxy.category (name, sort_order) VALUES
    ('数码电子', 1), ('教材书籍', 2), ('生活用品', 3), ('运动户外', 4),
    ('服饰鞋包', 5), ('乐器文娱', 6), ('其他', 99);

DO $seed$
DECLARE
    v_admin BIGINT; a BIGINT; b BIGINT; c BIGINT; d BIGINT; e BIGINT;
    cat_digital INT; cat_book INT; cat_life INT; cat_sport INT; cat_cloth INT; cat_fun INT;
    l BIGINT; o BIGINT; i INT; x BIGINT;
    mm1 BIGINT; mm2 BIGINT; ctr INTEGER; px BIGINT; q INTEGER; k INTEGER; spec RECORD; band RECORD;
    pool BIGINT[]; maker BIGINT; taker BIGINT; mside TEXT;
    r RECORD;
    history BIGINT[] := '{}';
BEGIN
    v_admin := hxy.register_user('admin',    '平台管理员', '123456', 0, 'ADMIN');
    a := hxy.register_user('23370001', '林同学', '123456', 800);
    b := hxy.register_user('23370002', '王同学', '123456', 800);
    c := hxy.register_user('23370003', '陈同学', '123456', 800);
    d := hxy.register_user('23370004', '赵同学', '123456', 800);
    e := hxy.register_user('23370005', '周同学', '123456', 500);

    SELECT category_id INTO cat_digital FROM hxy.category WHERE name = '数码电子';
    SELECT category_id INTO cat_book    FROM hxy.category WHERE name = '教材书籍';
    SELECT category_id INTO cat_life    FROM hxy.category WHERE name = '生活用品';
    SELECT category_id INTO cat_sport   FROM hxy.category WHERE name = '运动户外';
    SELECT category_id INTO cat_cloth   FROM hxy.category WHERE name = '服饰鞋包';
    SELECT category_id INTO cat_fun     FROM hxy.category WHERE name = '乐器文娱';

    -- ---------- 已完成的历史成交（为智能估价与看板提供样本；ago = 几天前完成）
    FOR r IN SELECT * FROM (VALUES
        (b, a, cat_digital, '罗技 M330 静音鼠标',        4::SMALLINT, 99,  60,  1),
        (c, d, cat_digital, '小米蓝牙耳机 Air2',          3::SMALLINT, 199, 95,  3),
        (d, a, cat_digital, '64GB U 盘',                 5::SMALLINT, 59,  45,  5),
        (b, c, cat_book,    '高等数学（同济第八版）上册',    3::SMALLINT, 52,  18,  7),
        (a, c, cat_book,    '数据库系统概论 第六版',      4::SMALLINT, 59,  30,  8),
        (d, b, cat_book,    '线性代数辅导讲义',           2::SMALLINT, 45,  12,  10),
        (c, b, cat_life,    '宿舍小台灯',                 4::SMALLINT, 89,  50,  11),
        (a, d, cat_life,    '折叠收纳箱 两只装',           3::SMALLINT, 60,  25,  13),
        (b, d, cat_sport,   '尤尼克斯羽毛球拍',            3::SMALLINT, 299, 140, 16),
        (c, a, cat_sport,   '瑜伽垫 加厚',                4::SMALLINT, 79,  40,  20),
        (c, b, cat_digital, '小米充电宝 10000mAh',        4::SMALLINT, 129, 65,  2),
        (a, d, cat_book,    '大学物理 第三版',            3::SMALLINT, 48,  15,  4),
        (d, c, cat_life,    '宿舍收纳推车',               4::SMALLINT, 79,  38,  6),
        (b, a, cat_sport,   '护膝一对',                   5::SMALLINT, 69,  50,  9),
        (c, d, cat_cloth,   '优衣库羽绒服 L 码',           4::SMALLINT, 499, 260, 12),
        (a, b, cat_fun,     '尤克里里 23 寸',             4::SMALLINT, 299, 150, 15),
        (d, a, cat_digital, '机械键盘腕托',               5::SMALLINT, 59,  40,  17),
        (b, c, cat_book,    'C Primer Plus 第六版',       3::SMALLINT, 89,  35,  19),
        -- 同款成交：让估价能按"同款"比价
        (b, c, cat_digital, '小米手环 8',                 4::SMALLINT, 249, 130, 5),
        (d, b, cat_digital, '小米手环 8 NFC 版',           5::SMALLINT, 299, 165, 14),
        (a, c, cat_book,    '高等数学（同济第八版）下册',    4::SMALLINT, 52,  22,  3),
        (c, b, cat_book,    '高等数学 同济第七版 上册',     3::SMALLINT, 47,  15,  18)
    ) AS t(seller, buyer, cat, title, cond, orig, price, ago)
    LOOP
        l := hxy.create_listing(r.seller, r.cat, r.title, '演示历史成交商品', r.cond, r.orig, r.price);
        o := hxy.place_order(l, r.buyer);
        PERFORM hxy.pay_order(o, r.buyer);
        PERFORM hxy.mark_order_delivered(o, r.seller);
        PERFORM hxy.complete_order(o, 'BUYER_CONFIRMED', r.buyer);
        history := history || ARRAY[o, r.ago];
    END LOOP;

    -- ---------- 在售商品
    PERFORM hxy.create_listing(a, cat_digital, 'iPad 第九代 64G 深空灰',
        '2023 年购入，一直贴膜带壳使用，电池健康 89%，附原装充电器。', 4::SMALLINT, 2499, 1450);
    PERFORM hxy.create_listing(b, cat_digital, '机械键盘 青轴 87 键',
        '换了静音键盘所以出，键帽无打油，送一套备用键帽。', 4::SMALLINT, 299, 160);
    PERFORM hxy.create_listing(c, cat_digital, 'Kindle Paperwhite 4',
        '看书神器，屏幕无划痕，带保护套。', 3::SMALLINT, 958, 420);
    PERFORM hxy.create_listing(d, cat_book, '数据结构（C 语言版）严蔚敏',
        '少量笔记，期末复习很好用。', 3::SMALLINT, 35, 15);
    PERFORM hxy.create_listing(a, cat_book, '考研英语真题 黄皮书 2026',
        '只做了前三年，后面全新。', 4::SMALLINT, 89, 40);
    PERFORM hxy.create_listing(e, cat_book, '概率论与数理统计 浙大第五版',
        '九成新，无笔记。', 4::SMALLINT, 42, 20);
    PERFORM hxy.create_listing(b, cat_life, '小熊电煮锅 1.2L',
        '宿舍可用的小功率，毕业清仓。', 4::SMALLINT, 129, 55);
    PERFORM hxy.create_listing(c, cat_life, '护眼台灯 无频闪',
        '三档调光，有轻微使用痕迹。', 3::SMALLINT, 159, 70);
    PERFORM hxy.create_listing(d, cat_sport, '迪卡侬山地自行车 27.5 寸',
        '骑了一年，刚换过刹车片，送车锁。', 3::SMALLINT, 1599, 680);
    PERFORM hxy.create_listing(e, cat_sport, '斯伯丁 7 号篮球',
        '室外球，气很足。', 3::SMALLINT, 199, 80);
    PERFORM hxy.create_listing(e, cat_digital, '小米手环 8 黑色',
        '戴了两个月，表带有轻微使用痕迹，充电器齐全。', 4::SMALLINT, 249, 145);
    PERFORM hxy.create_listing(b, cat_book, '高等数学（同济第八版）上下册',
        '两本一起出，上册有笔记，下册几乎全新。', 3::SMALLINT, 104, 40);
    PERFORM hxy.create_listing(a, cat_cloth, '北面冲锋衣 M 码',
        '只穿过两次，尺码不合适。', 5::SMALLINT, 1299, 780);
    PERFORM hxy.create_listing(d, cat_book, '英语四六级真题 近十年合订本',
        '六级考完出，听力音频二维码可用，只在前两套上写了答案。', 4::SMALLINT, 58, 26);
    PERFORM hxy.create_listing(c, cat_fun, '雅马哈 F310 民谣吉他',
        '送调音器、变调夹和琴包。', 4::SMALLINT, 899, 450);

    -- ---------- 进行中的订单（演示各状态）
    -- 待交付：赵同学买了王同学的机械键盘
    SELECT listing_id INTO l FROM hxy.listing WHERE title = '机械键盘 青轴 87 键';
    o := hxy.place_order(l, d);
    PERFORM hxy.pay_order(o, d);
    -- 待收货：林同学买了陈同学的护眼台灯
    SELECT listing_id INTO l FROM hxy.listing WHERE title = '护眼台灯 无频闪';
    o := hxy.place_order(l, a);
    PERFORM hxy.pay_order(o, a);
    PERFORM hxy.mark_order_delivered(o, c);
    -- 待核实：周同学买了赵同学的数据结构教材后申请取消
    SELECT listing_id INTO l FROM hxy.listing WHERE title = '数据结构（C 语言版）严蔚敏';
    o := hxy.place_order(l, e);
    PERFORM hxy.pay_order(o, e);
    PERFORM hxy.open_order_review(o, 'BUYER_CANCEL_REQUEST', e);

    -- ---------- 收藏与估价记录
    INSERT INTO hxy.favorite (user_id, listing_id)
    SELECT a, listing_id FROM hxy.listing WHERE title IN ('Kindle Paperwhite 4', '雅马哈 F310 民谣吉他');
    INSERT INTO hxy.favorite (user_id, listing_id)
    SELECT d, listing_id FROM hxy.listing WHERE title = 'iPad 第九代 64G 深空灰';
    PERFORM hxy.create_valuation(a, cat_digital, 'AirPods Pro 二代', 4::SMALLINT, 1899);
    PERFORM hxy.create_valuation(a, cat_book, '算法导论 第三版', 3::SMALLINT, 128);

    -- ---------- 拍卖：三场进行中（有竞价）、一场即将开始。出价同样走存储过程，冻结与退回都有流水。
    l := hxy.create_listing(b, cat_digital, 'Switch OLED 白色 双手柄', '国行，带原装底座和两副手柄，屏幕贴膜，无划痕。', 4::SMALLINT, 2599, 1200);
    x := hxy.create_auction(l, b, 120, 10, 200, INTERVAL '2 days');
    PERFORM hxy.place_bid(x, a, 120);
    PERFORM hxy.place_bid(x, c, 140);
    PERFORM hxy.place_bid(x, a, 160);
    PERFORM hxy.place_bid(x, d, 180);
    l := hxy.create_listing(c, cat_sport, '校运会限定纪念 T 恤 L 码', '今年校运会志愿者限定款，只洗过一次。', 5::SMALLINT, 99, 60);
    x := hxy.create_auction(l, c, 20, 5, NULL, INTERVAL '30 hours');
    PERFORM hxy.place_bid(x, e, 20);
    PERFORM hxy.place_bid(x, a, 25);
    PERFORM hxy.place_bid(x, e, 35);
    l := hxy.create_listing(d, cat_fun, 'BOSS DS-1 失真效果器', '经典橙色单块，接口无氧化，附原盒。', 4::SMALLINT, 520, 260);
    x := hxy.create_auction(l, d, 80, 10, 120, INTERVAL '3 days');
    PERFORM hxy.place_bid(x, b, 80);
    l := hxy.create_listing(a, cat_cloth, '学位服 硕士 可外借拍照', '毕业季拍照用过一次，含帽子和垂布。', 5::SMALLINT, 300, 100);
    PERFORM hxy.create_auction(l, a, 30, 5, NULL, INTERVAL '1 day', clock_timestamp() + INTERVAL '2 hours');

    -- ---------- 交易所现货：5 个品种；两个做市账户先成交 144 笔历史行情（完整履约），再挂出买卖盘
    mm1 := hxy.register_user('23379001', '做市商·阿鱼', '123456', 30000);
    mm2 := hxy.register_user('23379002', '做市商·小航', '123456', 30000);
    PERFORM setseed(0.42);
    FOR spec IN SELECT * FROM (VALUES
        ('SPORT', '校运会门票（看台区）', cat_sport, '张', 5, '校运会开幕式看台区门票，实名可转让。', 48, '{门票,看台}'::TEXT[]),
        ('GALA',  '迎新晚会门票',         cat_fun,   '张', 5, '迎新晚会大礼堂门票，含荧光棒。', 35, '{晚会}'::TEXT[]),
        ('MATH1', '高数（上）教材·九成新', cat_book,  '本', 4, '同济第七版，九成新，少量笔记。', 22, '{高等数学,高数}'::TEXT[]),
        ('CET',   '四六级真题套装',       cat_book,  '套', 4, '近十年真题 + 听力音频，未做题。', 30, '{四六级,英语四级,英语六级}'::TEXT[]),
        ('MERCH', '校庆限定文创礼盒',     cat_life,  '盒', 5, '校庆限定款：徽章、明信片、帆布袋。', 68, '{校庆,文创}'::TEXT[])
    ) v(code, name, cat, unit, cond, descr, ref, kw)
    LOOP
        ctr := hxy.ex_list_spot(v_admin, hxy.ex_create_product(v_admin, spec.code, spec.name, spec.cat, spec.unit,
                                                               spec.cond::SMALLINT, spec.descr, p_keywords => spec.kw), spec.ref);
        band := hxy.ex_price_band(ctr);
        px := spec.ref;
        FOR k IN 1 .. 144 LOOP
            -- 随机游走 + 向参考价回归，价格在区间内起伏而不会长期贴在涨跌停
            px := LEAST(band.limit_up, GREATEST(band.limit_down, px + round((random() - 0.5) * 3 + (spec.ref - px) * 0.08)::BIGINT));
            q := 1 + floor(random() * 3)::INT;
            IF k % 2 = 0 THEN   -- 偶数轮 mm1 挂卖、mm2 主动买入
                PERFORM hxy.ex_place_order(ctr, mm1, 'SELL', 'LIMIT', px, q, 'BOT');
                PERFORM hxy.ex_place_order(ctr, mm2, 'BUY', 'LIMIT', px, q, 'BOT');
            ELSE                -- 奇数轮买卖双方互换，两个账户的积分大致守恒
                PERFORM hxy.ex_place_order(ctr, mm1, 'BUY', 'LIMIT', px, q, 'BOT');
                PERFORM hxy.ex_place_order(ctr, mm2, 'SELL', 'LIMIT', px, q, 'BOT');
            END IF;
        END LOOP;
    END LOOP;
    -- 历史成交的实物订单全部走完交付与确认收货
    FOR o IN SELECT order_id FROM hxy.ex_trade ORDER BY ex_trade_id LOOP
        PERFORM hxy.mark_order_delivered(o, (SELECT l2.seller_id FROM hxy.trade_order t2 JOIN hxy.listing l2 USING (listing_id) WHERE t2.order_id = o));
        PERFORM hxy.complete_order(o, 'BUYER_CONFIRMED', (SELECT buyer_id FROM hxy.trade_order WHERE order_id = o));
    END LOOP;

    -- ---------- 交易所期货：风险准备金注资；5 个期货合约（含一个 5 分钟结算的演示合约），
    -- 做市账户与同学们之间成交 100 笔，形成多空持仓；价格向各自的"剧情目标"漂移（门票越近越贵、真题考后崩盘）
    PERFORM hxy.ex_fund_insurance(v_admin, 5000);
    pool := ARRAY[mm1, mm2, a, b, c, d, e];
    FOR spec IN SELECT * FROM (VALUES
        ('SPORT', 'SPORT-2704', '2027-04-17 17:00+08', '2027-04-20 12:00+08', '1 day',     52, 57),
        ('GALA',  'GALA-2709',  '2027-09-03 17:00+08', '2027-09-06 12:00+08', '1 day',     38, 41),
        ('CET',   'CET-2706',   '2027-06-10 17:00+08', '2027-06-13 12:00+08', '1 day',     32, 28),
        ('GOWN',  'GOWN-2706',  '2027-06-18 17:00+08', '2027-06-22 12:00+08', '1 day',     45, 50),
        ('MERCH', 'MERCH-2701', '2027-01-10 17:00+08', '2027-01-12 12:00+08', '5 minutes', 70, 74)
    ) v(code, symbol, last_trade, delivery, settle, ref, target)
    LOOP
        IF spec.code = 'GOWN' THEN  -- 学士服租用：只有期货，没有现货
            PERFORM hxy.ex_create_product(v_admin, 'GOWN', '学士服租用（一套）', cat_cloth, '套', 4::SMALLINT,
                                          '毕业季学士服租用一套（含帽、垂布），交割后线下领取。',
                                          p_keywords => ARRAY['学位服', '学士服']);
        END IF;
        ctr := hxy.ex_list_futures(v_admin, (SELECT product_id FROM hxy.ex_product WHERE code = spec.code), spec.ref,
                                   spec.last_trade::TIMESTAMPTZ, spec.delivery::TIMESTAMPTZ, spec.settle::INTERVAL, spec.symbol);
        band := hxy.ex_price_band(ctr);
        px := spec.ref;
        FOR k IN 1 .. 100 LOOP
            px := LEAST(band.limit_up, GREATEST(band.limit_down,
                        px + round((random() - 0.5) * 3 + (spec.target - px) * 0.05)::BIGINT));
            q := 1 + floor(random() * 3)::INT;
            maker := pool[1 + floor(random() * 7)::INT];
            taker := pool[1 + floor(random() * 7)::INT];
            CONTINUE WHEN maker = taker;
            mside := CASE WHEN random() < 0.5 THEN 'BUY' ELSE 'SELL' END;
            BEGIN  -- 某个同学保证金不够时，这一笔不成交（子事务回滚），继续下一笔
                PERFORM hxy.ex_place_order(ctr, maker, mside, 'LIMIT', px, q, 'BOT');
                PERFORM hxy.ex_place_order(ctr, taker, CASE mside WHEN 'BUY' THEN 'SELL' ELSE 'BUY' END, 'LIMIT', px, q, 'BOT');
            EXCEPTION WHEN OTHERS THEN NULL;
            END;
        END LOOP;
    END LOOP;

    -- ---------- 把历史数据分散到过去 20 天，让看板有真实的时间分布。
    -- 只用于演示数据：先让延迟约束立即检查，再临时关闭用户触发器，平移各时间字段后恢复。
    SET CONSTRAINTS ALL IMMEDIATE;
    ALTER TABLE hxy.trade_order DISABLE TRIGGER USER;
    ALTER TABLE hxy.point_transfer DISABLE TRIGGER USER;
    ALTER TABLE hxy.balance_ledger DISABLE TRIGGER USER;
    ALTER TABLE hxy.score_event DISABLE TRIGGER USER;
    ALTER TABLE hxy.listing DISABLE TRIGGER USER;
    ALTER TABLE hxy.price_history DISABLE TRIGGER USER;
    FOR i IN 1 .. array_length(history, 1) / 2 LOOP
        o := history[2 * i - 1];
        UPDATE hxy.trade_order
           SET created_at = created_at - make_interval(days => history[2 * i]::INT, hours => 30),
               payment_deadline_at = payment_deadline_at - make_interval(days => history[2 * i]::INT, hours => 30),
               paid_at = paid_at - make_interval(days => history[2 * i]::INT, hours => 29),
               delivered_at = delivered_at - make_interval(days => history[2 * i]::INT, hours => 6),
               auto_complete_at = auto_complete_at - make_interval(days => history[2 * i]::INT, hours => 6),
               completed_at = completed_at - make_interval(days => history[2 * i]::INT)
         WHERE order_id = o
        RETURNING listing_id INTO l;
        UPDATE hxy.point_transfer
           SET occurred_at = occurred_at - make_interval(days => history[2 * i]::INT,
                                                        hours => CASE event_type WHEN 'PAYMENT' THEN 29 ELSE 0 END)
         WHERE order_id = o;
        UPDATE hxy.score_event SET occurred_at = occurred_at - make_interval(days => history[2 * i]::INT)
         WHERE order_id = o;
        UPDATE hxy.listing
           SET created_at = created_at - make_interval(days => history[2 * i]::INT + 2),
               updated_at = updated_at - make_interval(days => history[2 * i]::INT)
         WHERE listing_id = l;
        UPDATE hxy.price_history SET changed_at = changed_at - make_interval(days => history[2 * i]::INT + 2)
         WHERE listing_id = l;
    END LOOP;
    -- 在售商品发布时间分散到最近 9 天；用户注册与初始积分发放提前到 30 天前
    UPDATE hxy.listing l2 SET created_at = l2.created_at - make_interval(days => (l2.listing_id % 9)::INT, hours => (l2.listing_id % 7)::INT),
                              updated_at = l2.updated_at - make_interval(days => (l2.listing_id % 9)::INT, hours => (l2.listing_id % 7)::INT)
     WHERE l2.status = 'ON_SALE';
    UPDATE hxy.price_history h SET changed_at = l2.created_at
      FROM hxy.listing l2 WHERE l2.listing_id = h.listing_id AND l2.status = 'ON_SALE';
    -- 进行中的拍卖改为一天前开拍，出价按先后分散到过去几个小时
    ALTER TABLE hxy.auction DISABLE TRIGGER USER;
    ALTER TABLE hxy.auction_bid DISABLE TRIGGER USER;
    UPDATE hxy.auction SET starts_at = starts_at - INTERVAL '1 day', created_at = created_at - INTERVAL '1 day'
     WHERE starts_at <= clock_timestamp();
    UPDATE hxy.auction_bid b SET placed_at = b.placed_at - make_interval(mins => (seq.k * 97 + 11)::INT)
      FROM (SELECT bid_id, row_number() OVER (PARTITION BY auction_id ORDER BY bid_id DESC) AS k
              FROM hxy.auction_bid) seq
     WHERE seq.bid_id = b.bid_id;
    UPDATE hxy.point_transfer t SET occurred_at = b.placed_at
      FROM hxy.auction_bid b WHERE t.bid_id = b.bid_id AND t.event_type = 'BID_HOLD';
    UPDATE hxy.point_transfer t
       SET occurred_at = (SELECT min(n.placed_at) FROM hxy.auction_bid n
                           WHERE n.auction_id = b.auction_id AND n.bid_id > b.bid_id)
      FROM hxy.auction_bid b WHERE t.bid_id = b.bid_id AND t.event_type = 'BID_RELEASE';
    ALTER TABLE hxy.auction ENABLE TRIGGER USER;
    ALTER TABLE hxy.auction_bid ENABLE TRIGGER USER;
    UPDATE hxy.app_user SET created_at = created_at - INTERVAL '30 days';
    UPDATE hxy.point_transfer SET occurred_at = occurred_at - INTERVAL '30 days' WHERE event_type = 'GRANT';
    ALTER TABLE hxy.trade_order ENABLE TRIGGER USER;
    ALTER TABLE hxy.point_transfer ENABLE TRIGGER USER;
    ALTER TABLE hxy.balance_ledger ENABLE TRIGGER USER;
    ALTER TABLE hxy.score_event ENABLE TRIGGER USER;
    ALTER TABLE hxy.listing ENABLE TRIGGER USER;
    ALTER TABLE hxy.price_history ENABLE TRIGGER USER;

    -- 交易所历史成交分散到过去 48 小时（每个合约最近一笔在 10 分钟前，往前每笔间隔 20 分钟），相关挂单、订单、转移同步平移
    CREATE TEMP TABLE seed_ex_shift ON COMMIT DROP AS
    SELECT t.ex_trade_id, t.buy_order_id, t.sell_order_id, t.order_id, tor.listing_id,
           make_interval(mins => (row_number() OVER (PARTITION BY t.contract_id ORDER BY t.ex_trade_id DESC) * 20 - 10)::INT) AS d
      FROM hxy.ex_trade t JOIN hxy.trade_order tor ON tor.order_id = t.order_id;
    ALTER TABLE hxy.ex_trade DISABLE TRIGGER USER;
    ALTER TABLE hxy.ex_order DISABLE TRIGGER USER;
    ALTER TABLE hxy.trade_order DISABLE TRIGGER USER;
    ALTER TABLE hxy.point_transfer DISABLE TRIGGER USER;
    ALTER TABLE hxy.score_event DISABLE TRIGGER USER;
    ALTER TABLE hxy.listing DISABLE TRIGGER USER;
    ALTER TABLE hxy.price_history DISABLE TRIGGER USER;
    UPDATE hxy.ex_trade t SET executed_at = t.executed_at - s.d FROM seed_ex_shift s WHERE s.ex_trade_id = t.ex_trade_id;
    UPDATE hxy.ex_order eo SET created_at = eo.created_at - s.d, updated_at = eo.updated_at - s.d
      FROM seed_ex_shift s WHERE eo.ex_order_id IN (s.buy_order_id, s.sell_order_id);
    UPDATE hxy.trade_order tor
       SET created_at = tor.created_at - s.d, paid_at = tor.paid_at - s.d, delivered_at = tor.delivered_at - s.d,
           auto_complete_at = tor.auto_complete_at - s.d, completed_at = tor.completed_at - s.d
      FROM seed_ex_shift s WHERE s.order_id = tor.order_id;
    UPDATE hxy.point_transfer pt SET occurred_at = pt.occurred_at - s.d
      FROM seed_ex_shift s WHERE pt.order_id = s.order_id OR pt.ex_order_id IN (s.buy_order_id, s.sell_order_id);
    UPDATE hxy.score_event se SET occurred_at = se.occurred_at - s.d FROM seed_ex_shift s WHERE se.order_id = s.order_id;
    UPDATE hxy.listing l2 SET created_at = l2.created_at - s.d, updated_at = l2.updated_at - s.d
      FROM seed_ex_shift s WHERE l2.listing_id = s.listing_id;
    UPDATE hxy.price_history h SET changed_at = h.changed_at - s.d FROM seed_ex_shift s WHERE h.listing_id = s.listing_id;
    ALTER TABLE hxy.ex_trade ENABLE TRIGGER USER;
    ALTER TABLE hxy.ex_order ENABLE TRIGGER USER;
    ALTER TABLE hxy.trade_order ENABLE TRIGGER USER;
    ALTER TABLE hxy.point_transfer ENABLE TRIGGER USER;
    ALTER TABLE hxy.score_event ENABLE TRIGGER USER;
    ALTER TABLE hxy.listing ENABLE TRIGGER USER;
    ALTER TABLE hxy.price_history ENABLE TRIGGER USER;

    -- 期货历史成交同样分散到过去 40 小时（每笔间隔 25 分钟），开仓时间随之提前
    CREATE TEMP TABLE seed_fut_shift ON COMMIT DROP AS
    SELECT t.ex_trade_id, t.buy_order_id, t.sell_order_id,
           make_interval(mins => (row_number() OVER (PARTITION BY t.contract_id ORDER BY t.ex_trade_id DESC) * 25 - 7)::INT) AS d
      FROM hxy.ex_trade t JOIN hxy.ex_contract fc ON fc.contract_id = t.contract_id
     WHERE fc.kind = 'FUTURES';
    ALTER TABLE hxy.ex_trade DISABLE TRIGGER USER;
    ALTER TABLE hxy.ex_order DISABLE TRIGGER USER;
    ALTER TABLE hxy.ex_position DISABLE TRIGGER USER;
    UPDATE hxy.ex_trade t SET executed_at = t.executed_at - s.d FROM seed_fut_shift s WHERE s.ex_trade_id = t.ex_trade_id;
    UPDATE hxy.ex_order eo SET created_at = eo.created_at - s.d, updated_at = eo.updated_at - s.d
      FROM seed_fut_shift s WHERE eo.ex_order_id IN (s.buy_order_id, s.sell_order_id);
    UPDATE hxy.ex_position SET opened_at = opened_at - make_interval(mins => (25 + (user_id * 37 + contract_id * 11) % 1800)::INT)
     WHERE opened_at IS NOT NULL;
    ALTER TABLE hxy.ex_trade ENABLE TRIGGER USER;
    ALTER TABLE hxy.ex_order ENABLE TRIGGER USER;
    ALTER TABLE hxy.ex_position ENABLE TRIGGER USER;

    -- 补出过去两天的每日结算价（收盘价成为今天的涨跌停基准），期货按结算价盯市划转；再由做市账户挂出买卖各 5 档
    SET CONSTRAINTS ALL DEFERRED;  -- 上面为平移时间改成了立即检查；恢复为提交时检查复式记账
    UPDATE hxy.ex_contract SET next_settle_at = next_settle_at - INTERVAL '3 days';
    PERFORM hxy.ex_roll_settlements();
    FOR ctr IN SELECT contract_id FROM hxy.ex_contract ORDER BY contract_id LOOP
        band := hxy.ex_price_band(ctr);
        -- 最新价可能在今天的涨跌停之外（结算价取的是零点收盘价），先夹到区间内再向两侧挂单
        px := LEAST(band.limit_up, GREATEST(band.limit_down, (SELECT last_price FROM hxy.v_ex_ticker WHERE contract_id = ctr)));
        FOR k IN 1 .. 5 LOOP
            IF px + k <= band.limit_up THEN
                PERFORM hxy.ex_place_order(ctr, mm1, 'SELL', 'LIMIT', px + k, 1 + floor(random() * 6)::INT, 'BOT');
            END IF;
            IF px - k >= band.limit_down THEN
                PERFORM hxy.ex_place_order(ctr, mm2, 'BUY', 'LIMIT', px - k, 1 + floor(random() * 6)::INT, 'BOT');
            END IF;
        END LOOP;
    END LOOP;
END
$seed$;

COMMIT;
