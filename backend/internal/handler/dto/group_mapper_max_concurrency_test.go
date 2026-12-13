package dto

import (
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/service"
	"github.com/stretchr/testify/require"
)

func TestGroupMapperIncludesMaxConcurrency(t *testing.T) {
	group := &service.Group{
		ID:             3,
		Name:           "Free",
		Platform:       service.PlatformOpenAI,
		Status:         service.StatusActive,
		MaxConcurrency: 2,
	}

	require.Equal(t, 2, GroupFromService(group).MaxConcurrency)
	require.Equal(t, 2, GroupFromServiceShallow(group).MaxConcurrency)
	require.Equal(t, 2, GroupFromServiceAdmin(group).MaxConcurrency)
}
