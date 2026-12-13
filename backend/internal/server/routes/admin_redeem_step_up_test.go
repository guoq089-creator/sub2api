package routes

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/handler"
	servermiddleware "github.com/Wei-Shaw/sub2api/internal/server/middleware"
	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
)

func redeemStepUpTestGate(c *gin.Context) {
	c.Next()
}

func TestAdminRedeemCodeSensitiveRoutesRequireStepUp(t *testing.T) {
	gin.SetMode(gin.TestMode)
	router := gin.New()
	handlers := &handler.Handlers{Admin: &handler.AdminHandlers{}}
	chains := map[string]string{}

	adminAuth := servermiddleware.AdminAuthMiddleware(func(c *gin.Context) {
		chains[c.FullPath()] = strings.Join(c.HandlerNames(), "\n")
		servermiddleware.AbortWithError(c, http.StatusForbidden, "FORBIDDEN", "Admin access required")
	})
	auditLog := servermiddleware.AuditLogMiddleware(func(c *gin.Context) { c.Next() })
	stepUp := servermiddleware.StepUpAuthMiddleware(redeemStepUpTestGate)
	RegisterAdminRoutes(router.Group("/api/v1"), handlers, adminAuth, auditLog, stepUp, nil, nil)

	protected := []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/api/v1/admin/redeem-codes"},
		{http.MethodGet, "/api/v1/admin/redeem-codes/export"},
		{http.MethodGet, "/api/v1/admin/redeem-codes/1"},
		{http.MethodPost, "/api/v1/admin/redeem-codes/create-and-redeem"},
		{http.MethodPost, "/api/v1/admin/redeem-codes/generate"},
		{http.MethodDelete, "/api/v1/admin/redeem-codes/1"},
		{http.MethodPost, "/api/v1/admin/redeem-codes/batch-delete"},
		{http.MethodPost, "/api/v1/admin/redeem-codes/batch-update"},
		{http.MethodPost, "/api/v1/admin/redeem-codes/1/expire"},
	}

	for _, route := range protected {
		recorder := httptest.NewRecorder()
		router.ServeHTTP(recorder, httptest.NewRequest(route.method, route.path, nil))
		require.Equal(t, http.StatusForbidden, recorder.Code, route.path)
	}

	for _, route := range protected {
		fullPath := ""
		for path := range chains {
			if strings.HasSuffix(path, strings.TrimPrefix(route.path, "/api/v1")) ||
				(strings.Contains(route.path, "/1") && strings.Contains(path, "/:id")) {
				fullPath = path
				break
			}
		}
		require.NotEmpty(t, fullPath, route.path)
		require.Contains(t, chains[fullPath], "redeemStepUpTestGate", fullPath)
	}

	recorder := httptest.NewRecorder()
	router.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/admin/redeem-codes/stats", nil))
	require.Equal(t, http.StatusForbidden, recorder.Code)
	require.NotContains(t, chains["/api/v1/admin/redeem-codes/stats"], "redeemStepUpTestGate")
}
