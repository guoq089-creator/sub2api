//go:build unit

package service

import (
	"context"
	"strings"
	"testing"

	"github.com/Wei-Shaw/sub2api/internal/payment"
	"github.com/stretchr/testify/require"
)

var providerConfigEncryptionTestKey = []byte("0123456789abcdef0123456789abcdef")

func TestProviderConfigSecretsAreEncryptedAtRestAndMasked(t *testing.T) {
	ctx := context.Background()
	client := newPaymentConfigServiceTestClient(t)
	svc := NewPaymentConfigService(client, nil, providerConfigEncryptionTestKey)

	instance, err := svc.CreateProviderInstance(ctx, CreateProviderInstanceRequest{
		ProviderKey: payment.TypeAlipay,
		Name:        "encrypted-sandbox-draft",
		Config: map[string]string{
			"environment": "sandbox",
			"appId":       "app-id",
			"privateKey":  "private-secret-must-not-appear",
			"publicKey":   "alipay-public-secret",
			"sellerId":    "seller-id",
			"notifyUrl":   "https://mochenke.cc/api/v1/payment/webhook/alipay",
			"returnUrl":   "https://mochenke.cc/payment/result",
		},
		SupportedTypes: []string{payment.TypeAlipay},
		Enabled:        false,
	})
	require.NoError(t, err)

	saved, err := client.PaymentProviderInstance.Get(ctx, instance.ID)
	require.NoError(t, err)
	require.True(t, strings.HasPrefix(saved.Config, "v2:"))
	require.NotContains(t, saved.Config, "private-secret-must-not-appear")
	require.NotContains(t, saved.Config, "alipay-public-secret")

	listed, err := svc.ListProviderInstancesWithConfig(ctx)
	require.NoError(t, err)
	require.Len(t, listed, 1)
	require.NotContains(t, listed[0].Config, "privateKey")
	require.NotContains(t, listed[0].Config, "publicKey")
	require.Equal(t, "sandbox", listed[0].Config["environment"])
	require.Equal(t, "app-id", listed[0].Config["appId"])
}

func TestProviderConfigWrongKeyFailsClosed(t *testing.T) {
	ctx := context.Background()
	client := newPaymentConfigServiceTestClient(t)
	svc := NewPaymentConfigService(client, nil, providerConfigEncryptionTestKey)
	instance, err := svc.CreateProviderInstance(ctx, CreateProviderInstanceRequest{
		ProviderKey: payment.TypeAlipay,
		Name:        "wrong-key-draft",
		Config:      validAlipayProviderConfig(t),
		Enabled:     false,
	})
	require.NoError(t, err)
	saved, err := client.PaymentProviderInstance.Get(ctx, instance.ID)
	require.NoError(t, err)

	wrong := NewPaymentConfigService(client, nil, []byte("abcdef0123456789abcdef0123456789"))
	_, err = wrong.decryptConfig(saved.Config)
	require.ErrorContains(t, err, "unavailable")
}

func TestProviderConfigLegacyRowsAreRewrappedAndRotate(t *testing.T) {
	ctx := context.Background()
	client := newPaymentConfigServiceTestClient(t)
	legacyPlaintext := `{"environment":"sandbox","appId":"legacy-app","privateKey":"legacy-secret"}`
	instance, err := client.PaymentProviderInstance.Create().
		SetProviderKey(payment.TypeAlipay).
		SetName("legacy-plaintext-draft").
		SetConfig(legacyPlaintext).
		SetSupportedTypes(payment.TypeAlipay).
		SetEnabled(false).
		Save(ctx)
	require.NoError(t, err)

	oldKey := []byte("11111111111111111111111111111111")
	newKey := []byte("22222222222222222222222222222222")
	cipher, err := payment.NewProviderConfigCipher(newKey, oldKey, oldKey)
	require.NoError(t, err)
	svc := NewPaymentConfigServiceWithCipher(client, nil, oldKey, cipher)
	changed, err := svc.RewrapProviderConfigs(ctx)
	require.NoError(t, err)
	require.Equal(t, 1, changed)

	saved, err := client.PaymentProviderInstance.Get(ctx, instance.ID)
	require.NoError(t, err)
	require.True(t, strings.HasPrefix(saved.Config, "v2:"))
	cfg, err := svc.decryptConfig(saved.Config)
	require.NoError(t, err)
	require.Equal(t, "legacy-secret", cfg["privateKey"])

	// A second pass with the same current key is idempotent.
	changed, err = svc.RewrapProviderConfigs(ctx)
	require.NoError(t, err)
	require.Zero(t, changed)
}

func TestProvidePaymentConfigServiceRequiresKeyForExistingProviderConfig(t *testing.T) {
	ctx := context.Background()
	client := newPaymentConfigServiceTestClient(t)
	missingCipher, err := payment.NewProviderConfigCipher(nil, nil, nil)
	require.NoError(t, err)

	svc, err := ProvidePaymentConfigService(client, nil, nil, missingCipher)
	require.NoError(t, err)
	require.NotNil(t, svc)

	_, err = client.PaymentProviderInstance.Create().
		SetProviderKey(payment.TypeAlipay).
		SetName("encrypted-config-without-key").
		SetConfig(`{"environment":"sandbox","privateKey":"secret"}`).
		SetSupportedTypes(payment.TypeAlipay).
		SetEnabled(false).
		Save(ctx)
	require.NoError(t, err)

	svc, err = ProvidePaymentConfigService(client, nil, nil, missingCipher)
	require.Nil(t, svc)
	require.ErrorContains(t, err, "PAYMENT_PROVIDER_ENCRYPTION_KEY is unavailable")
}
