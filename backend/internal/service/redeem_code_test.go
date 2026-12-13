package service

import (
	"context"
	"math"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestRedeemCodeExpiry(t *testing.T) {
	now := time.Now().UTC()
	past := now.Add(-time.Hour)
	future := now.Add(time.Hour)

	tests := []struct {
		name        string
		code        RedeemCode
		wantExpired bool
		wantCanUse  bool
	}{
		{
			name:        "unused without expiry can be used",
			code:        RedeemCode{Status: StatusUnused},
			wantExpired: false,
			wantCanUse:  true,
		},
		{
			name:        "unused before expiry can be used",
			code:        RedeemCode{Status: StatusUnused, ExpiresAt: &future},
			wantExpired: false,
			wantCanUse:  true,
		},
		{
			name:        "unused after expiry cannot be used",
			code:        RedeemCode{Status: StatusUnused, ExpiresAt: &past},
			wantExpired: true,
			wantCanUse:  false,
		},
		{
			name:        "explicit expired status is expired",
			code:        RedeemCode{Status: StatusExpired},
			wantExpired: true,
			wantCanUse:  false,
		},
		{
			name:        "used code remains used even after expiry time",
			code:        RedeemCode{Status: StatusUsed, ExpiresAt: &past},
			wantExpired: false,
			wantCanUse:  false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			require.Equal(t, tt.wantExpired, tt.code.IsExpiredAt(now))
			require.Equal(t, tt.wantCanUse, tt.code.CanUse())
		})
	}
}

func TestValidateBalanceRedeemDenomination(t *testing.T) {
	for _, value := range []float64{10, 50, 100, 200, 500, 1000} {
		require.NoError(t, ValidateBalanceRedeemDenomination(RedeemTypeBalance, value))
	}
	for _, value := range []float64{0, 35, 99.99, -10, math.NaN(), math.Inf(1)} {
		err := ValidateBalanceRedeemDenomination(RedeemTypeBalance, value)
		require.Error(t, err)
	}
	require.NoError(t, ValidateBalanceRedeemDenomination(RedeemTypeConcurrency, 35))
}

func TestRedeemCodeCreationEntrypointsRejectNonWhitelistedBalanceValue(t *testing.T) {
	ctx := context.Background()
	_, err := (&RedeemService{}).GenerateCodes(ctx, GenerateCodesRequest{
		Count: 1,
		Type:  RedeemTypeBalance,
		Value: 35,
	})
	require.Error(t, err)

	_, err = (&adminServiceImpl{}).GenerateRedeemCodes(ctx, &GenerateRedeemCodesInput{
		Count: 1,
		Type:  RedeemTypeBalance,
		Value: 35,
	})
	require.Error(t, err)
}
