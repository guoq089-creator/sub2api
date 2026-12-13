// Package deployment describes how a process participates in the Mochenke
// blue/green deployment. It is intentionally small and dependency-free so the
// server, repository bootstrap, and tests all use the same rules.
package deployment

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
)

const (
	RoleActive  = "active"
	RoleStandby = "standby"

	envRole               = "MOCHENKE_INSTANCE_ROLE"
	envBackgroundWorkers  = "MOCHENKE_BACKGROUND_WORKERS"
	envSkipMigrations     = "MOCHENKE_SKIP_MIGRATIONS"
	envInAppUpdate        = "MOCHENKE_IN_APP_UPDATE"
	envManagedRelease     = "MOCHENKE_MANAGED_RELEASE"
	envPromotionEnabled   = "MOCHENKE_WORKER_PROMOTION_ENABLED"
	envPromotionToken     = "MOCHENKE_WORKER_PROMOTION_TOKEN"
	envPromotionStateFile = "MOCHENKE_WORKER_PROMOTION_STATE_FILE"
	managedVersionMarker  = "-mochenke"
	defaultInstanceRole   = RoleActive
)

var (
	workersPromoted atomic.Bool
	workerRegistry  struct {
		sync.Mutex
		pending []func()
	}
)

// Role returns the normalized deployment role. An empty value preserves the
// historical single-instance behavior and means active.
func Role() string {
	role := strings.ToLower(strings.TrimSpace(os.Getenv(envRole)))
	if role == "" {
		return defaultInstanceRole
	}
	return role
}

// Validate rejects misspelled roles instead of silently starting a second set
// of background workers.
func Validate() error {
	switch Role() {
	case RoleActive, RoleStandby:
		return nil
	default:
		return fmt.Errorf("%s must be %q or %q, got %q", envRole, RoleActive, RoleStandby, os.Getenv(envRole))
	}
}

func IsStandby() bool {
	return Role() == RoleStandby
}

// BackgroundWorkersEnabled gates process-wide schedulers, probes, email
// delivery, retention jobs, and other work that must have exactly one owner.
// A standby can still serve HTTP for smoke tests, but never starts these jobs.
func BackgroundWorkersEnabled() bool {
	if workersPromoted.Load() {
		return true
	}
	if promotionMarkerExists() {
		workersPromoted.Store(true)
		return true
	}
	if IsStandby() {
		return false
	}
	return boolEnv(envBackgroundWorkers, true)
}

// RegisterBackgroundWorker starts a shared worker in an active process or
// queues it in a standby. A verified release controller can promote a standby
// after traffic has moved, without restarting the HTTP process.
func RegisterBackgroundWorker(start func()) {
	if start == nil {
		return
	}
	if BackgroundWorkersEnabled() {
		start()
		return
	}
	workerRegistry.Lock()
	workerRegistry.pending = append(workerRegistry.pending, start)
	workerRegistry.Unlock()
}

// PromoteBackgroundWorkers starts every queue shared worker exactly once.
func PromoteBackgroundWorkers() int {
	if err := persistPromotionMarker(); err != nil {
		return -1
	}
	workersPromoted.Store(true)
	workerRegistry.Lock()
	pending := workerRegistry.pending
	workerRegistry.pending = nil
	workerRegistry.Unlock()
	for _, start := range pending {
		start()
	}
	return len(pending)
}

func WorkersPromoted() bool {
	return workersPromoted.Load()
}

// ResetWorkerPromotionForTests clears process-local promotion state. It is not
// used by the server and exists only so package tests can isolate this global.
func ResetWorkerPromotionForTests() {
	workersPromoted.Store(false)
	if path := promotionMarkerPath(); path != "" {
		_ = os.Remove(path)
	}
	workerRegistry.Lock()
	workerRegistry.pending = nil
	workerRegistry.Unlock()
}

func promotionMarkerPath() string {
	return strings.TrimSpace(os.Getenv(envPromotionStateFile))
}

func promotionMarkerExists() bool {
	path := promotionMarkerPath()
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func persistPromotionMarker() error {
	path := promotionMarkerPath()
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	return os.WriteFile(path, []byte("promoted\n"), 0o600)
}

func WorkerPromotionEnabled() bool {
	return IsStandby() &&
		boolEnv(envPromotionEnabled, false) &&
		strings.TrimSpace(os.Getenv(envPromotionToken)) != ""
}

func ValidWorkerPromotionToken(token string) bool {
	expected := strings.TrimSpace(os.Getenv(envPromotionToken))
	actual := strings.TrimSpace(token)
	if expected == "" || actual == "" || len(expected) != len(actual) {
		return false
	}
	var diff byte
	for i := range expected {
		diff |= expected[i] ^ actual[i]
	}
	return diff == 0
}

// MigrationsEnabled allows a candidate to start against a prepared database
// without two versions racing to change its schema.
func MigrationsEnabled() bool {
	if IsStandby() {
		return false
	}
	return boolEnv(envSkipMigrations, false) == false
}

// IsManagedBuild identifies Mochenke builds that must never be replaced by
// the upstream in-process binary updater. The version marker is the primary
// signal; the explicit marker supports version strings without the suffix.
func IsManagedBuild(version string) bool {
	if boolEnv(envManagedRelease, false) {
		return true
	}
	return strings.Contains(strings.ToLower(strings.TrimSpace(version)), managedVersionMarker)
}

// InAppLifecycleAllowed controls update, rollback, and restart endpoints that
// mutate the running application binary or terminate the process. Managed
// builds must use the external stage/switch tooling instead.
func InAppLifecycleAllowed(version string) bool {
	if IsManagedBuild(version) {
		return false
	}
	return boolEnv(envInAppUpdate, true)
}

func boolEnv(name string, defaultValue bool) bool {
	raw := strings.ToLower(strings.TrimSpace(os.Getenv(name)))
	switch raw {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return defaultValue
	}
}
