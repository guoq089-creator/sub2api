//go:build unit

package service

import (
	"context"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/payment"
	infraerrors "github.com/Wei-Shaw/sub2api/internal/pkg/errors"
	"github.com/stretchr/testify/require"
)

func TestBalanceRechargeUsesFixedCNYAmounts(t *testing.T) {
	svc := &PaymentService{}
	for _, amount := range []float64{10, 50, 100, 200, 500, 1000} {
		plan, err := svc.validateOrderInput(
			context.Background(),
			CreateOrderRequest{OrderType: payment.OrderTypeBalance, Amount: amount},
			&PaymentConfig{},
		)
		require.NoError(t, err, "amount %.2f must be accepted", amount)
		require.Nil(t, plan)
	}
}

func TestBalanceRechargeRejectsUnsupportedAmount(t *testing.T) {
	svc := &PaymentService{}
	for _, amount := range []float64{1, 20, 35, 49.99, 101, 999.99, 1000.01, 5000} {
		plan, err := svc.validateOrderInput(
			context.Background(),
			CreateOrderRequest{OrderType: payment.OrderTypeBalance, Amount: amount},
			&PaymentConfig{},
		)
		require.Nil(t, plan)
		require.Equal(t, "INVALID_BALANCE_RECHARGE_AMOUNT", infraerrors.Reason(err))
	}
}
