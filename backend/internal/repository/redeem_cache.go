package repository

import (
	"context"
	"fmt"
	"time"

	"github.com/Wei-Shaw/sub2api/internal/service"
	"github.com/redis/go-redis/v9"
)

const (
	redeemRateLimitKeyPrefix = "redeem:ratelimit:v2:"
	redeemIPRateLimitPrefix  = "redeem:ip-ratelimit:v1:"
	redeemLockKeyPrefix      = "redeem:lock:"
	redeemRateLimitWindow    = 10 * time.Minute
	redeemSecurityMetricTTL  = 15 * time.Minute
	redeemHighValueThreshold = 500.0
)

var incrementRedeemAttemptScript = redis.NewScript(`
local current = redis.call('INCR', KEYS[1])
local ttl = redis.call('PTTL', KEYS[1])

if current == 1 or ttl == -1 then
  redis.call('PEXPIRE', KEYS[1], ARGV[1])
end

return current
`)

// redeemRateLimitKey generates the Redis key for redeem attempt rate limiting.
func redeemRateLimitKey(userID int64) string {
	return fmt.Sprintf("%s%d", redeemRateLimitKeyPrefix, userID)
}

// redeemLockKey generates the Redis key for redeem code locking.
func redeemLockKey(code string) string {
	return redeemLockKeyPrefix + code
}

func redeemIPRateLimitKey(clientIP string) string {
	return redeemIPRateLimitPrefix + clientIP
}

type redeemCache struct {
	rdb *redis.Client
}

func NewRedeemCache(rdb *redis.Client) service.RedeemCache {
	return &redeemCache{rdb: rdb}
}

func (c *redeemCache) GetRedeemAttemptCount(ctx context.Context, userID int64) (int, error) {
	key := redeemRateLimitKey(userID)
	count, err := c.rdb.Get(ctx, key).Int()
	if err == redis.Nil {
		return 0, nil
	}
	return count, err
}

func (c *redeemCache) IncrementRedeemAttemptCount(ctx context.Context, userID int64) error {
	key := redeemRateLimitKey(userID)
	if err := c.incrementTTLKey(ctx, key, redeemRateLimitWindow); err != nil {
		return err
	}
	return c.incrementTTLKey(
		ctx,
		service.RedeemSecurityMetricKey(service.RedeemSecurityMetricFailures, time.Now()),
		redeemSecurityMetricTTL,
	)
}

func (c *redeemCache) GetRedeemIPAttemptCount(ctx context.Context, clientIP string) (int, error) {
	count, err := c.rdb.Get(ctx, redeemIPRateLimitKey(clientIP)).Int()
	if err == redis.Nil {
		return 0, nil
	}
	return count, err
}

func (c *redeemCache) IncrementRedeemIPAttemptCount(ctx context.Context, clientIP string) error {
	if clientIP == "" {
		return nil
	}
	return c.incrementTTLKey(ctx, redeemIPRateLimitKey(clientIP), redeemRateLimitWindow)
}

func (c *redeemCache) RecordRedeemSuccess(ctx context.Context, value float64) error {
	now := time.Now()
	if err := c.incrementTTLKey(
		ctx,
		service.RedeemSecurityMetricKey(service.RedeemSecurityMetricSuccesses, now),
		redeemSecurityMetricTTL,
	); err != nil {
		return err
	}
	if value < redeemHighValueThreshold {
		return nil
	}
	return c.incrementTTLKey(
		ctx,
		service.RedeemSecurityMetricKey(service.RedeemSecurityMetricHighValueSuccesses, now),
		redeemSecurityMetricTTL,
	)
}

func (c *redeemCache) incrementTTLKey(ctx context.Context, key string, ttl time.Duration) error {
	return incrementRedeemAttemptScript.Run(
		ctx,
		c.rdb,
		[]string{key},
		ttl.Milliseconds(),
	).Err()
}

func (c *redeemCache) AcquireRedeemLock(ctx context.Context, code string, ttl time.Duration) (bool, error) {
	key := redeemLockKey(code)
	return c.rdb.SetNX(ctx, key, 1, ttl).Result()
}

func (c *redeemCache) ReleaseRedeemLock(ctx context.Context, code string) error {
	key := redeemLockKey(code)
	return c.rdb.Del(ctx, key).Err()
}
