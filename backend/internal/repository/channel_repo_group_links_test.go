//go:build unit

package repository

import (
	"context"
	"regexp"
	"testing"

	"github.com/DATA-DOG/go-sqlmock"
	"github.com/stretchr/testify/require"
)

func newChannelGroupLinkTestRepo(t *testing.T) (*channelRepository, sqlmock.Sqlmock) {
	t.Helper()
	db, mock, err := sqlmock.New()
	require.NoError(t, err)
	t.Cleanup(func() { _ = db.Close() })
	return &channelRepository{db: db}, mock
}

func TestGetGroupIDsExcludesSoftDeletedGroups(t *testing.T) {
	repo, mock := newChannelGroupLinkTestRepo(t)
	mock.ExpectQuery(regexp.QuoteMeta(
		`SELECT cg.group_id
		 FROM channel_groups cg
		 JOIN groups g ON g.id = cg.group_id
		 WHERE cg.channel_id = $1
		   AND g.deleted_at IS NULL
		 ORDER BY cg.group_id`,
	)).
		WithArgs(int64(1)).
		WillReturnRows(sqlmock.NewRows([]string{"group_id"}).AddRow(int64(7)).AddRow(int64(8)))

	groupIDs, err := repo.GetGroupIDs(context.Background(), 1)
	require.NoError(t, err)
	require.Equal(t, []int64{7, 8}, groupIDs)
	require.NoError(t, mock.ExpectationsWereMet())
}

func TestBatchLoadGroupIDsExcludesSoftDeletedGroups(t *testing.T) {
	repo, mock := newChannelGroupLinkTestRepo(t)
	mock.ExpectQuery(regexp.QuoteMeta(
		`SELECT cg.channel_id, cg.group_id
		 FROM channel_groups cg
		 JOIN groups g ON g.id = cg.group_id
		 WHERE cg.channel_id = ANY($1)
		   AND g.deleted_at IS NULL
		 ORDER BY cg.channel_id, cg.group_id`,
	)).
		WithArgs(sqlmock.AnyArg()).
		WillReturnRows(sqlmock.NewRows([]string{"channel_id", "group_id"}).
			AddRow(int64(1), int64(7)).
			AddRow(int64(1), int64(8)))

	groupIDs, err := repo.batchLoadGroupIDs(context.Background(), []int64{1})
	require.NoError(t, err)
	require.Equal(t, map[int64][]int64{1: {7, 8}}, groupIDs)
	require.NoError(t, mock.ExpectationsWereMet())
}
