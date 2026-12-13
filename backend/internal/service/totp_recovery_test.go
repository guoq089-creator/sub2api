//go:build unit

package service

import (
	"context"
	"regexp"
	"testing"

	"github.com/stretchr/testify/require"
)

type totpRecoveryStoreStub struct {
	hashes map[string]struct{}
}

func (s *totpRecoveryStoreStub) Replace(_ context.Context, _ int64, hashes []string) error {
	s.hashes = make(map[string]struct{}, len(hashes))
	for _, hash := range hashes {
		s.hashes[hash] = struct{}{}
	}
	return nil
}

func (s *totpRecoveryStoreStub) Consume(_ context.Context, _ int64, hash string) (bool, error) {
	if _, ok := s.hashes[hash]; !ok {
		return false, nil
	}
	delete(s.hashes, hash)
	return true, nil
}

func (s *totpRecoveryStoreStub) Count(context.Context, int64) (int, error) {
	return len(s.hashes), nil
}

func (s *totpRecoveryStoreStub) DeleteAll(context.Context, int64) error {
	s.hashes = nil
	return nil
}

func TestGenerateRecoveryCodesStoresOnlyHashesAndConsumesOneTime(t *testing.T) {
	store := &totpRecoveryStoreStub{}
	svc := NewTotpService(nil, nil, nil, store, nil, nil, nil)

	codes, err := svc.generateAndStoreRecoveryCodes(context.Background(), 42)
	require.NoError(t, err)
	require.Len(t, codes, recoveryCodeCount)
	require.Len(t, store.hashes, recoveryCodeCount)
	format := regexp.MustCompile(`^[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}$`)
	for _, code := range codes {
		require.Regexp(t, format, code)
		require.NotContains(t, store.hashes, code)
	}

	require.Equal(t, recoveryCodeHash(42, codes[0]), recoveryCodeHash(42, normalizeRecoveryCode(codes[0])))
	require.NoError(t, svc.VerifyRecoveryCode(context.Background(), 42, codes[0]))
	require.Equal(t, recoveryCodeCount-1, len(store.hashes))
	require.ErrorIs(t, svc.VerifyRecoveryCode(context.Background(), 42, codes[0]), ErrRecoveryCodeInvalid)
}

func TestRecoveryCodeHashIsBoundToUser(t *testing.T) {
	code := "ABCD-EFGH-IJKL-MNOP"
	require.NotEqual(t, recoveryCodeHash(1, code), recoveryCodeHash(2, code))
}
