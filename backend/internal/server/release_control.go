package server

import (
	"net/http"

	"github.com/Wei-Shaw/sub2api/internal/deployment"
	"github.com/gin-gonic/gin"
)

const releasePromotionTokenHeader = "X-Mochenke-Release-Token"

// RegisterReleaseControlRoutes exposes a token-gated, one-way promotion
// endpoint used only while a standby candidate is being activated. Public
// instances keep the endpoint disabled, and the response intentionally hides
// whether it exists when promotion is not configured.
func RegisterReleaseControlRoutes(r *gin.Engine) {
	group := r.Group("/internal/mochenke/release")
	group.Use(func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		if !deployment.WorkerPromotionEnabled() {
			c.AbortWithStatus(http.StatusNotFound)
			return
		}
		if !deployment.ValidWorkerPromotionToken(c.GetHeader(releasePromotionTokenHeader)) {
			c.AbortWithStatus(http.StatusUnauthorized)
			return
		}
		c.Next()
	})

	group.GET("/status", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{
			"role":             deployment.Role(),
			"workers_promoted": deployment.WorkersPromoted(),
		})
	})
	group.POST("/promote-workers", func(c *gin.Context) {
		started := deployment.PromoteBackgroundWorkers()
		if started < 0 {
			c.JSON(http.StatusInternalServerError, gin.H{
				"promoted": false,
				"error":    "worker promotion state could not be persisted",
			})
			return
		}
		c.JSON(http.StatusOK, gin.H{
			"promoted": true,
			"started":  started,
		})
	})
}
