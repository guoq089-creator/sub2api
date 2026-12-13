package repository

import (
	"context"
	"fmt"
	"strings"

	dbent "github.com/Wei-Shaw/sub2api/ent"
	"github.com/Wei-Shaw/sub2api/ent/securitysecret"
	"github.com/Wei-Shaw/sub2api/internal/service"
)

const totpRecoveryCodeKeyPrefix = "totp_recovery:"

type totpRecoveryCodeRepository struct {
	client *dbent.Client
}

func NewTotpRecoveryCodeRepository(client *dbent.Client) service.TotpRecoveryCodeStore {
	return &totpRecoveryCodeRepository{client: client}
}

func totpRecoveryCodePrefix(userID int64) string {
	return fmt.Sprintf("%s%d:", totpRecoveryCodeKeyPrefix, userID)
}

func totpRecoveryCodeKey(userID int64, codeHash string) string {
	return totpRecoveryCodePrefix(userID) + strings.ToLower(strings.TrimSpace(codeHash))
}

func (r *totpRecoveryCodeRepository) Replace(ctx context.Context, userID int64, codeHashes []string) error {
	if r == nil || r.client == nil {
		return fmt.Errorf("totp recovery repository unavailable")
	}
	tx, err := r.client.Tx(ctx)
	if err != nil {
		return fmt.Errorf("start totp recovery transaction: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.SecuritySecret.Delete().
		Where(securitysecret.KeyHasPrefix(totpRecoveryCodePrefix(userID))).
		Exec(ctx); err != nil {
		return fmt.Errorf("delete existing totp recovery codes: %w", err)
	}

	builders := make([]*dbent.SecuritySecretCreate, 0, len(codeHashes))
	for _, hash := range codeHashes {
		hash = strings.TrimSpace(hash)
		if hash == "" {
			return fmt.Errorf("empty totp recovery code hash")
		}
		builders = append(builders, tx.SecuritySecret.Create().
			SetKey(totpRecoveryCodeKey(userID, hash)).
			SetValue("v1"))
	}
	if len(builders) > 0 {
		if err := tx.SecuritySecret.CreateBulk(builders...).Exec(ctx); err != nil {
			return fmt.Errorf("store totp recovery codes: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit totp recovery codes: %w", err)
	}
	return nil
}

func (r *totpRecoveryCodeRepository) Consume(ctx context.Context, userID int64, codeHash string) (bool, error) {
	if r == nil || r.client == nil {
		return false, fmt.Errorf("totp recovery repository unavailable")
	}
	deleted, err := r.client.SecuritySecret.Delete().
		Where(securitysecret.KeyEQ(totpRecoveryCodeKey(userID, codeHash))).
		Exec(ctx)
	if err != nil {
		return false, fmt.Errorf("consume totp recovery code: %w", err)
	}
	return deleted == 1, nil
}

func (r *totpRecoveryCodeRepository) Count(ctx context.Context, userID int64) (int, error) {
	if r == nil || r.client == nil {
		return 0, fmt.Errorf("totp recovery repository unavailable")
	}
	count, err := r.client.SecuritySecret.Query().
		Where(securitysecret.KeyHasPrefix(totpRecoveryCodePrefix(userID))).
		Count(ctx)
	if err != nil {
		return 0, fmt.Errorf("count totp recovery codes: %w", err)
	}
	return count, nil
}

func (r *totpRecoveryCodeRepository) DeleteAll(ctx context.Context, userID int64) error {
	if r == nil || r.client == nil {
		return fmt.Errorf("totp recovery repository unavailable")
	}
	if _, err := r.client.SecuritySecret.Delete().
		Where(securitysecret.KeyHasPrefix(totpRecoveryCodePrefix(userID))).
		Exec(ctx); err != nil {
		return fmt.Errorf("delete totp recovery codes: %w", err)
	}
	return nil
}
