package admin

import (
	"bytes"
	"encoding/json"
	"net/http/httptest"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
)

func TestUpdateGroupRequestLimitFieldsTriState(t *testing.T) {
	t.Run("omitted means unchanged", func(t *testing.T) {
		var req UpdateGroupRequest
		require.NoError(t, json.Unmarshal([]byte(`{}`), &req))
		require.Nil(t, req.DailyLimitUSD.ToServiceInput())
		require.Nil(t, req.WeeklyLimitUSD.ToServiceInput())
		require.Nil(t, req.MonthlyLimitUSD.ToServiceInput())
	})

	t.Run("null means unlimited", func(t *testing.T) {
		var req UpdateGroupRequest
		require.NoError(t, json.Unmarshal([]byte(`{"daily_limit_usd":null}`), &req))
		limit := req.DailyLimitUSD.ToServiceInput()
		require.NotNil(t, limit)
		require.Negative(t, *limit)
	})

	t.Run("number is preserved", func(t *testing.T) {
		var req UpdateGroupRequest
		require.NoError(t, json.Unmarshal([]byte(`{"weekly_limit_usd":0,"monthly_limit_usd":42.5}`), &req))
		require.Equal(t, 0.0, *req.WeeklyLimitUSD.ToServiceInput())
		require.Equal(t, 42.5, *req.MonthlyLimitUSD.ToServiceInput())
	})
}

func TestGroupMaxConcurrencyBinding(t *testing.T) {
	gin.SetMode(gin.TestMode)
	bind := func(target any, body string) error {
		context, _ := gin.CreateTestContext(httptest.NewRecorder())
		context.Request = httptest.NewRequest("POST", "/", bytes.NewBufferString(body))
		context.Request.Header.Set("Content-Type", "application/json")
		return context.ShouldBindJSON(target)
	}

	t.Run("create accepts zero and positive values", func(t *testing.T) {
		for _, body := range []string{`{"name":"g","max_concurrency":0}`, `{"name":"g","max_concurrency":50}`} {
			var request CreateGroupRequest
			require.NoError(t, bind(&request, body))
		}
	})

	t.Run("update distinguishes omitted and zero", func(t *testing.T) {
		var omitted UpdateGroupRequest
		require.NoError(t, bind(&omitted, `{}`))
		require.Nil(t, omitted.MaxConcurrency)

		var zero UpdateGroupRequest
		require.NoError(t, bind(&zero, `{"max_concurrency":0}`))
		require.NotNil(t, zero.MaxConcurrency)
		require.Zero(t, *zero.MaxConcurrency)
	})

	t.Run("negative values are rejected", func(t *testing.T) {
		var createRequest CreateGroupRequest
		require.Error(t, bind(&createRequest, `{"name":"g","max_concurrency":-1}`))

		var updateRequest UpdateGroupRequest
		require.Error(t, bind(&updateRequest, `{"max_concurrency":-1}`))
	})
}
