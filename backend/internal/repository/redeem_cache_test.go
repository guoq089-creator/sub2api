//go:build unit

package repository

import (
	"context"
	"math"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/service"
	"github.com/alicebob/miniredis/v2"
	"github.com/redis/go-redis/v9"
	"github.com/stretchr/testify/require"
)

func TestRedeemRateLimitKey(t *testing.T) {
	tests := []struct {
		name     string
		userID   int64
		expected string
	}{
		{
			name:     "normal_user_id",
			userID:   123,
			expected: "redeem:ratelimit:v2:123",
		},
		{
			name:     "zero_user_id",
			userID:   0,
			expected: "redeem:ratelimit:v2:0",
		},
		{
			name:     "negative_user_id",
			userID:   -1,
			expected: "redeem:ratelimit:v2:-1",
		},
		{
			name:     "max_int64",
			userID:   math.MaxInt64,
			expected: "redeem:ratelimit:v2:9223372036854775807",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := redeemRateLimitKey(tc.userID)
			require.Equal(t, tc.expected, got)
		})
	}
}

func TestRedeemLockKey(t *testing.T) {
	tests := []struct {
		name     string
		code     string
		expected string
	}{
		{
			name:     "normal_code",
			code:     "ABC123",
			expected: "redeem:lock:ABC123",
		},
		{
			name:     "empty_code",
			code:     "",
			expected: "redeem:lock:",
		},
		{
			name:     "code_with_special_chars",
			code:     "CODE-2024:test",
			expected: "redeem:lock:CODE-2024:test",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := redeemLockKey(tc.code)
			require.Equal(t, tc.expected, got)
		})
	}
}

func TestRedeemCacheIPLimitAndSecurityMetrics(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	cache := NewRedeemCache(rdb).(*redeemCache)
	ctx := context.Background()

	require.NoError(t, cache.IncrementRedeemIPAttemptCount(ctx, "198.51.100.9"))
	require.NoError(t, cache.IncrementRedeemIPAttemptCount(ctx, "198.51.100.9"))
	count, err := cache.GetRedeemIPAttemptCount(ctx, "198.51.100.9")
	require.NoError(t, err)
	require.Equal(t, 2, count)

	require.NoError(t, cache.IncrementRedeemAttemptCount(ctx, 42))
	failureKeys, err := rdb.Keys(ctx, "redeem:security:"+service.RedeemSecurityMetricFailures+":*").Result()
	require.NoError(t, err)
	require.Len(t, failureKeys, 1)
	require.Equal(t, "1", rdb.Get(ctx, failureKeys[0]).Val())

	require.NoError(t, cache.RecordRedeemSuccess(ctx, 500))
	successKeys, err := rdb.Keys(ctx, "redeem:security:"+service.RedeemSecurityMetricSuccesses+":*").Result()
	require.NoError(t, err)
	require.Len(t, successKeys, 1)
	highValueKeys, err := rdb.Keys(ctx, "redeem:security:"+service.RedeemSecurityMetricHighValueSuccesses+":*").Result()
	require.NoError(t, err)
	require.Len(t, highValueKeys, 1)
	require.Equal(t, "1", rdb.Get(ctx, highValueKeys[0]).Val())
}
