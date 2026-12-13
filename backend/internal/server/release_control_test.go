//go:build unit

package server

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/deployment"
	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
)

func TestReleaseControlRequiresTokenAndPromotesStandbyWorkers(t *testing.T) {
	t.Setenv("MOCHENKE_INSTANCE_ROLE", deployment.RoleStandby)
	t.Setenv("MOCHENKE_WORKER_PROMOTION_ENABLED", "true")
	t.Setenv("MOCHENKE_WORKER_PROMOTION_TOKEN", "test-promotion-token")
	deployment.ResetWorkerPromotionForTests()
	t.Cleanup(deployment.ResetWorkerPromotionForTests)

	gin.SetMode(gin.TestMode)
	router := gin.New()
	RegisterReleaseControlRoutes(router)

	unauthorized := httptest.NewRecorder()
	router.ServeHTTP(unauthorized, httptest.NewRequest(http.MethodPost, "/internal/mochenke/release/promote-workers", nil))
	require.Equal(t, http.StatusUnauthorized, unauthorized.Code)

	authorized := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "/internal/mochenke/release/promote-workers", nil)
	req.Header.Set(releasePromotionTokenHeader, "test-promotion-token")
	router.ServeHTTP(authorized, req)
	require.Equal(t, http.StatusOK, authorized.Code)
	require.Contains(t, authorized.Body.String(), `"promoted":true`)
	require.True(t, deployment.WorkersPromoted())
}
