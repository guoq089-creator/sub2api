//go:build unit

package deployment

import (
	"os"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestRoleDefaultsToActive(t *testing.T) {
	t.Setenv(envRole, "")
	require.Equal(t, RoleActive, Role())
	require.NoError(t, Validate())
	require.True(t, BackgroundWorkersEnabled())
	require.True(t, MigrationsEnabled())
}

func TestStandbyNeverRunsSharedWorkersOrMigrations(t *testing.T) {
	t.Setenv(envRole, RoleStandby)
	t.Setenv(envBackgroundWorkers, "true")
	t.Setenv(envSkipMigrations, "false")

	require.NoError(t, Validate())
	require.True(t, IsStandby())
	require.False(t, BackgroundWorkersEnabled())
	require.False(t, MigrationsEnabled())
}

func TestActiveCanDisableWorkersAndMigrationsExplicitly(t *testing.T) {
	t.Setenv(envRole, RoleActive)
	t.Setenv(envBackgroundWorkers, "false")
	t.Setenv(envSkipMigrations, "true")

	require.False(t, BackgroundWorkersEnabled())
	require.False(t, MigrationsEnabled())
}

func TestInvalidRoleFailsValidation(t *testing.T) {
	t.Setenv(envRole, "standy")

	err := Validate()
	require.Error(t, err)
	require.Contains(t, err.Error(), envRole)
}

func TestManagedBuildBlocksInAppLifecycleEvenIfEnvRequestsIt(t *testing.T) {
	t.Setenv(envManagedRelease, "")
	t.Setenv(envInAppUpdate, "true")

	require.True(t, IsManagedBuild("0.2.27-mochenke-r16-home-compact"))
	require.False(t, InAppLifecycleAllowed("0.2.27-mochenke-r16-home-compact"))
}

func TestOfficialBuildCanUseInAppLifecycleUnlessDisabled(t *testing.T) {
	t.Setenv(envManagedRelease, "")
	t.Setenv(envInAppUpdate, "")
	require.True(t, InAppLifecycleAllowed("0.2.28"))

	t.Setenv(envInAppUpdate, "false")
	require.False(t, InAppLifecycleAllowed("0.2.28"))
}

func TestStandbyQueuesWorkersUntilVerifiedPromotion(t *testing.T) {
	workersPromoted.Store(false)
	ResetWorkerPromotionForTests()
	t.Cleanup(ResetWorkerPromotionForTests)

	t.Setenv(envRole, RoleStandby)
	started := 0
	RegisterBackgroundWorker(func() { started++ })
	require.Zero(t, started)
	require.False(t, WorkersPromoted())

	require.Equal(t, 1, PromoteBackgroundWorkers())
	require.Equal(t, 1, started)
	require.True(t, WorkersPromoted())

	require.Zero(t, PromoteBackgroundWorkers())
	require.Equal(t, 1, started)
	RegisterBackgroundWorker(func() { started++ })
	require.Equal(t, 2, started)
}

func TestWorkerPromotionRequiresStandbyFlagAndToken(t *testing.T) {
	t.Setenv(envRole, RoleStandby)
	t.Setenv(envPromotionEnabled, "true")
	t.Setenv(envPromotionToken, "0123456789abcdef")

	require.True(t, WorkerPromotionEnabled())
	require.True(t, ValidWorkerPromotionToken("0123456789abcdef"))
	require.False(t, ValidWorkerPromotionToken("fedcba9876543210"))

	t.Setenv(envRole, RoleActive)
	require.False(t, WorkerPromotionEnabled())
}

func TestPromotionMarkerSurvivesProcessRestart(t *testing.T) {
	ResetWorkerPromotionForTests()
	t.Cleanup(ResetWorkerPromotionForTests)
	t.Setenv(envRole, RoleStandby)
	t.Setenv(envPromotionStateFile, t.TempDir()+"/workers-promoted")

	require.False(t, BackgroundWorkersEnabled())
	PromoteBackgroundWorkers()
	require.FileExists(t, os.Getenv(envPromotionStateFile))

	workersPromoted.Store(false)
	require.True(t, BackgroundWorkersEnabled())
}

func TestPromotionFailsWithoutStartingWorkersWhenMarkerCannotBeWritten(t *testing.T) {
	ResetWorkerPromotionForTests()
	t.Cleanup(ResetWorkerPromotionForTests)
	t.Setenv(envRole, RoleStandby)
	t.Setenv(envPromotionStateFile, "/proc/1/mochenke-workers-promoted")

	started := 0
	RegisterBackgroundWorker(func() { started++ })
	require.Equal(t, -1, PromoteBackgroundWorkers())
	require.Zero(t, started)
	require.False(t, WorkersPromoted())
}
