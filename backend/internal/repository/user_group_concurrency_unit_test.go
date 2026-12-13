package repository

import (
	"context"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/pkg/ctxkey"
	"github.com/Wei-Shaw/sub2api/internal/service"
	"github.com/alicebob/miniredis/v2"
	"github.com/redis/go-redis/v9"
	"github.com/stretchr/testify/require"
)

type userGroupTestCache interface {
	service.ConcurrencyCache
	service.UserGroupConcurrencyCache
}

func newUserGroupConcurrencyTestCache(t *testing.T) (userGroupTestCache, *concurrencyCache, *miniredis.Miniredis) {
	t.Helper()
	server := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: server.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	cache := NewConcurrencyCache(rdb, 15, 900).(*concurrencyCache)
	return cache, cache, server
}

func userGroupTestContext(groupID int64, maxConcurrency int) context.Context {
	group := &service.Group{
		ID:             groupID,
		Platform:       service.PlatformOpenAI,
		Status:         service.StatusActive,
		Hydrated:       true,
		MaxConcurrency: maxConcurrency,
	}
	return context.WithValue(context.Background(), ctxkey.Group, group)
}

func TestUserGroupSlot_DimensionsAndLimits(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()

	ok, err := cache.AcquireUserGroupSlot(ctx, 101, 3, 10, 2, "r1")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 101, 3, 10, 2, "r2")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 101, 3, 10, 2, "r3")
	require.NoError(t, err)
	require.False(t, ok, "the third slot for user 101 in group 3 must be rejected")

	ok, err = cache.AcquireUserGroupSlot(ctx, 102, 3, 10, 2, "other-user")
	require.NoError(t, err)
	require.True(t, ok, "another user must have an independent group allowance")

	ok, err = cache.AcquireUserGroupSlot(ctx, 101, 4, 10, 2, "other-group")
	require.NoError(t, err)
	require.True(t, ok, "another group must have an independent per-user allowance")

	require.NoError(t, cache.ReleaseUserGroupSlot(ctx, 101, 3, "r1"))
	require.NoError(t, cache.ReleaseUserGroupSlot(ctx, 101, 3, "r1"), "release must be idempotent")
	ok, err = cache.AcquireUserGroupSlot(ctx, 101, 3, 10, 2, "r3")
	require.NoError(t, err)
	require.True(t, ok)
}

func TestUserGroupSlot_UserGlobalLimitIntersectsEveryGroup(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()

	ok, err := cache.AcquireUserGroupSlot(ctx, 201, 3, 2, 10, "g3-r1")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 201, 4, 2, 10, "g4-r1")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 201, 5, 2, 10, "g5-r1")
	require.NoError(t, err)
	require.False(t, ok, "the user-global cap must apply across groups")

	ok, err = cache.AcquireUserGroupSlot(ctx, 202, 3, 2, 10, "other-user")
	require.NoError(t, err)
	require.True(t, ok, "the global cap is per user, not platform-wide")
}

func TestUserGroupSlot_GroupLimitAppliesWhenUserGlobalLimitIsUnlimited(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()

	ok, err := cache.AcquireUserGroupSlot(ctx, 221, 3, 0, 2, "r1")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 221, 3, 0, 2, "r2")
	require.NoError(t, err)
	require.True(t, ok)
	ok, err = cache.AcquireUserGroupSlot(ctx, 221, 3, 0, 2, "r3")
	require.NoError(t, err)
	require.False(t, ok, "the group cap must still apply when the user-global cap is unlimited")
}

func TestUserGroupSlot_RejectedAcquireCleansPartialMembership(t *testing.T) {
	cache, rawCache, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()

	ok, err := cache.AcquireUserGroupSlot(ctx, 251, 3, 10, 10, "next")
	require.NoError(t, err)
	require.True(t, ok)
	require.NoError(t, rawCache.rdb.ZRem(ctx, userSlotKey(251), "next").Err())
	now, err := rawCache.redisUnixSeconds(ctx)
	require.NoError(t, err)
	require.NoError(t, rawCache.rdb.ZAdd(ctx, userSlotKey(251), redis.Z{Score: float64(now), Member: "blocker"}).Err())

	ok, err = cache.AcquireUserGroupSlot(ctx, 251, 3, 1, 10, "next")
	require.NoError(t, err)
	require.False(t, ok)
	groupCount, err := rawCache.rdb.ZCard(ctx, userGroupSlotKey(251, 3)).Result()
	require.NoError(t, err)
	require.Zero(t, groupCount, "a rejected acquire must not leave an orphaned group slot")
}

func TestConcurrencyService_GroupContextUsesAtomicDualSlot(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	svc := service.NewConcurrencyService(cache)
	ctx := userGroupTestContext(3, 2)

	first, err := svc.AcquireUserSlot(ctx, 301, 10)
	require.NoError(t, err)
	require.True(t, first.Acquired)
	second, err := svc.AcquireUserSlot(ctx, 301, 10)
	require.NoError(t, err)
	require.True(t, second.Acquired)
	third, err := svc.AcquireUserSlot(ctx, 301, 10)
	require.NoError(t, err)
	require.False(t, third.Acquired)

	first.ReleaseFunc()
	first.ReleaseFunc()
	fourth, err := svc.AcquireUserSlot(ctx, 301, 10)
	require.NoError(t, err)
	require.True(t, fourth.Acquired, "API-key-independent release must restore the shared group slot")
}

func TestUserGroupSlot_MultiInstanceDoesNotOverIssue(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	ctx := userGroupTestContext(3, 7)
	services := []*service.ConcurrencyService{
		service.NewConcurrencyService(cache),
		service.NewConcurrencyService(cache),
	}

	const attempts = 128
	start := make(chan struct{})
	releases := make(chan func(), attempts)
	var wg sync.WaitGroup
	var acquiredCount atomic.Int64
	for i := 0; i < attempts; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			<-start
			result, err := services[i%len(services)].AcquireUserSlot(ctx, 401, 1000)
			require.NoError(t, err)
			if result.Acquired {
				acquiredCount.Add(1)
				releases <- result.ReleaseFunc
			}
		}(i)
	}
	close(start)
	wg.Wait()
	close(releases)

	require.EqualValues(t, 7, acquiredCount.Load())
	for release := range releases {
		release()
	}

	result, err := services[0].AcquireUserSlot(ctx, 401, 1000)
	require.NoError(t, err)
	require.True(t, result.Acquired, "all slots must be reusable after release")
}

func TestUserGroupSlot_ExpiredAndRefreshedSlots(t *testing.T) {
	cache, rawCache, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()
	ok, err := cache.AcquireUserGroupSlot(ctx, 501, 3, 10, 10, "refresh-me")
	require.NoError(t, err)
	require.True(t, ok)

	now, err := rawCache.redisUnixSeconds(ctx)
	require.NoError(t, err)
	userKey := userSlotKey(501)
	groupKey := userGroupSlotKey(501, 3)
	require.NoError(t, rawCache.rdb.ZAdd(ctx, userKey, redis.Z{Score: float64(now - 1), Member: "refresh-me"}).Err())
	require.NoError(t, rawCache.rdb.ZAdd(ctx, groupKey, redis.Z{Score: float64(now - 1), Member: "refresh-me"}).Err())
	owned, err := cache.RefreshUserGroupSlot(ctx, 501, 3, "refresh-me")
	require.NoError(t, err)
	require.True(t, owned)
	userScore, err := rawCache.rdb.ZScore(ctx, userKey, "refresh-me").Result()
	require.NoError(t, err)
	require.GreaterOrEqual(t, userScore, float64(now))

	// Simulate a crashed request whose membership has aged past the TTL.
	require.NoError(t, rawCache.rdb.ZAdd(ctx, userKey, redis.Z{Score: float64(now - 901), Member: "refresh-me"}).Err())
	require.NoError(t, rawCache.rdb.ZAdd(ctx, groupKey, redis.Z{Score: float64(now - 901), Member: "refresh-me"}).Err())
	ok, err = cache.AcquireUserGroupSlot(ctx, 501, 3, 10, 1, "after-crash")
	require.NoError(t, err)
	require.True(t, ok, "expired crashed slots must be reclaimed without operator cleanup")
}

func TestUserGroupSlot_ConcurrentAttemptsNeverExceedCap(t *testing.T) {
	cache, _, _ := newUserGroupConcurrencyTestCache(t)
	ctx := context.Background()
	const cap = 5

	var acquired atomic.Int64
	var wg sync.WaitGroup
	for i := 0; i < 200; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			ok, err := cache.AcquireUserGroupSlot(ctx, 601, 3, 100, cap, fmt.Sprintf("request-%d", i))
			require.NoError(t, err)
			if ok {
				acquired.Add(1)
			}
		}(i)
	}
	wg.Wait()
	require.EqualValues(t, cap, acquired.Load())
}
