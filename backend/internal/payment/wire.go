package payment

import (
	"encoding/hex"
	"fmt"
	"log/slog"
	"os"
	"strings"

	dbent "github.com/Wei-Shaw/sub2api/ent"
	"github.com/Wei-Shaw/sub2api/internal/config"
	"github.com/google/wire"
)

// EncryptionKey is a named type for the payment encryption key (AES-256, 32 bytes).
// Using a named type avoids Wire ambiguity with other []byte parameters.
type EncryptionKey []byte

const (
	ProviderConfigEncryptionKeyEnv         = "PAYMENT_PROVIDER_ENCRYPTION_KEY"
	ProviderConfigEncryptionPreviousKeyEnv = "PAYMENT_PROVIDER_ENCRYPTION_KEY_PREVIOUS"
)

// ProvideEncryptionKey derives the payment encryption key from the TOTP encryption key in config.
// When the key is empty, nil is returned (payment features that need encryption will be disabled).
// When the key is non-empty but invalid (bad hex or wrong length), an error is returned
// to prevent startup with a misconfigured encryption key.
func ProvideEncryptionKey(cfg *config.Config) (EncryptionKey, error) {
	if cfg == nil {
		slog.Warn("payment encryption key not configured — encrypted payment config and resume signing will be unavailable")
		return nil, nil
	}
	keyHex := strings.TrimSpace(cfg.Totp.EncryptionKey)
	if keyHex == "" {
		slog.Warn("payment encryption key not configured — encrypted payment config will be unavailable")
		return nil, nil
	}
	// Reject auto-generated TOTP keys for payment signing.
	// They change across restarts/instances and can silently break resume-token flows.
	if !cfg.Totp.EncryptionKeyConfigured {
		slog.Warn("payment encryption/signing key is not explicitly configured; set TOTP_ENCRYPTION_KEY to enable payment resume tokens")
		return nil, nil
	}
	key, err := hex.DecodeString(keyHex)
	if err != nil {
		return nil, fmt.Errorf("invalid payment encryption key (hex decode): %w", err)
	}
	if len(key) != 32 {
		return nil, fmt.Errorf("payment encryption key must be 32 bytes, got %d", len(key))
	}
	return EncryptionKey(key), nil
}

// ProvideProviderConfigCipher loads an independent provider-credential key
// from server-only environment variables. A missing key is allowed only when
// the database contains no provider config rows; writes then remain disabled.
func ProvideProviderConfigCipher(cfg *config.Config) (*ProviderConfigCipher, error) {
	currentHex := strings.TrimSpace(os.Getenv(ProviderConfigEncryptionKeyEnv))
	previousHex := strings.TrimSpace(os.Getenv(ProviderConfigEncryptionPreviousKeyEnv))
	if currentHex == "" {
		slog.Warn("payment provider encryption key not configured; saving new provider secrets is disabled")
	} else if previousHex != "" {
		slog.Info("payment provider encryption key rotation mode enabled")
	}

	current, err := decodeProviderConfigEnvKey("current", currentHex)
	if err != nil {
		return nil, err
	}
	previous, err := decodeProviderConfigEnvKey("previous", previousHex)
	if err != nil {
		return nil, err
	}

	var legacy []byte
	if cfg != nil && cfg.Totp.EncryptionKeyConfigured {
		legacyHex := strings.TrimSpace(cfg.Totp.EncryptionKey)
		legacy, err = hex.DecodeString(legacyHex)
		if err != nil {
			return nil, fmt.Errorf("invalid legacy payment provider encryption key: %w", err)
		}
		if len(legacy) != AES256KeySize {
			return nil, fmt.Errorf("legacy payment provider encryption key must be 32 bytes")
		}
	}
	return NewProviderConfigCipher(current, previous, legacy)
}

func decodeProviderConfigEnvKey(name, value string) ([]byte, error) {
	if value == "" {
		return nil, nil
	}
	key, err := hex.DecodeString(value)
	if err != nil {
		return nil, fmt.Errorf("invalid %s payment provider encryption key: %w", name, err)
	}
	if len(key) != AES256KeySize {
		return nil, fmt.Errorf("%s payment provider encryption key must be 32 bytes", name)
	}
	return key, nil
}

// ProvideRegistry creates an empty payment provider registry.
// Providers are registered at runtime after application startup.
func ProvideRegistry() *Registry {
	return NewRegistry()
}

// ProvideDefaultLoadBalancer creates a DefaultLoadBalancer backed by the ent client.
func ProvideDefaultLoadBalancer(client *dbent.Client, cipher *ProviderConfigCipher) *DefaultLoadBalancer {
	return NewDefaultLoadBalancerWithCipher(client, cipher)
}

// ProviderSet is the Wire provider set for the payment package.
var ProviderSet = wire.NewSet(
	ProvideEncryptionKey,
	ProvideProviderConfigCipher,
	ProvideRegistry,
	ProvideDefaultLoadBalancer,
	wire.Bind(new(LoadBalancer), new(*DefaultLoadBalancer)),
)
