-- Redeem security alerts. Metrics are minute buckets maintained in Redis and
-- intentionally contain no card code.

SET lock_timeout = '5s';
SET statement_timeout = '2min';

INSERT INTO ops_alert_rules (
    name, description, enabled, metric_type, operator, threshold,
    window_minutes, sustained_minutes, severity, notify_email, cooldown_minutes,
    created_at, updated_at
) VALUES (
    '卡密兑换失败激增',
    '5 分钟内失败兑换超过 30 次时告警，可能正在发生批量猜卡或撞库',
    true, 'redeem_failure_count', '>', 30.0,
    5, 1, 'P1', true, 15, NOW(), NOW()
) ON CONFLICT (name) DO NOTHING;

INSERT INTO ops_alert_rules (
    name, description, enabled, metric_type, operator, threshold,
    window_minutes, sustained_minutes, severity, notify_email, cooldown_minutes,
    created_at, updated_at
) VALUES (
    '高面值卡密兑换异常',
    '5 分钟内 500 元及以上卡密兑换成功超过 3 次时告警，请核对订单和库存',
    true, 'redeem_high_value_success_count', '>', 3.0,
    5, 1, 'P1', true, 15, NOW(), NOW()
) ON CONFLICT (name) DO NOTHING;
