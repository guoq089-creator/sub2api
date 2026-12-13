package service

import (
	"crypto/rand"
	"encoding/hex"
	"math"
	"time"

	infraerrors "github.com/Wei-Shaw/sub2api/internal/pkg/errors"
)

type RedeemCode struct {
	ID        int64
	Code      string
	Type      string
	Value     float64
	Status    string
	UsedBy    *int64
	UsedAt    *time.Time
	Notes     string
	CreatedAt time.Time
	ExpiresAt *time.Time

	GroupID      *int64
	ValidityDays int

	User  *User
	Group *Group
}

func (r *RedeemCode) IsUsed() bool {
	return r.Status == StatusUsed
}

func (r *RedeemCode) IsExpired() bool {
	return r.IsExpiredAt(time.Now())
}

func (r *RedeemCode) IsExpiredAt(now time.Time) bool {
	if r == nil {
		return false
	}
	if r.Status == StatusExpired {
		return true
	}
	return r.Status == StatusUnused && r.ExpiresAt != nil && !r.ExpiresAt.After(now)
}

func (r *RedeemCode) CanUse() bool {
	return r.Status == StatusUnused && !r.IsExpired()
}

func GenerateRedeemCode() (string, error) {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// ValidateBalanceRedeemDenomination prevents new sellable balance cards from
// using accidental or arbitrary amounts. Existing rows are intentionally not
// rewritten; this validation applies only when new cards are created.
func ValidateBalanceRedeemDenomination(codeType string, value float64) error {
	if codeType != RedeemTypeBalance {
		return nil
	}
	if math.IsNaN(value) || math.IsInf(value, 0) {
		return infraerrors.BadRequest("REDEEM_CODE_VALUE_INVALID", "balance redeem code value is invalid")
	}
	switch value {
	case 10, 50, 100, 200, 500, 1000:
		return nil
	default:
		return infraerrors.BadRequest(
			"REDEEM_CODE_VALUE_NOT_ALLOWED",
			"balance redeem code value must be one of: 10, 50, 100, 200, 500, 1000",
		)
	}
}
