package payment

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func providerCipherTestKey(fill byte) []byte {
	return []byte(strings.Repeat(string([]byte{fill}), AES256KeySize))
}

func TestProviderConfigCipherRoundTripAndRotate(t *testing.T) {
	oldKey := providerCipherTestKey('a')
	newKey := providerCipherTestKey('b')
	plaintext := []byte(`{"privateKey":"secret-private","appId":"sandbox-app"}`)

	oldCipher, err := NewProviderConfigCipher(oldKey, nil, nil)
	require.NoError(t, err)
	stored, err := oldCipher.Encrypt(plaintext)
	require.NoError(t, err)
	require.True(t, oldCipher.NeedsRewrap(stored) == false)
	require.NotContains(t, stored, "secret-private")

	rotatedCipher, err := NewProviderConfigCipher(newKey, oldKey, oldKey)
	require.NoError(t, err)
	decrypted, err := rotatedCipher.Decrypt(stored)
	require.NoError(t, err)
	require.JSONEq(t, string(plaintext), string(decrypted))
	require.True(t, rotatedCipher.NeedsRewrap(stored))

	rewrapped, err := rotatedCipher.Encrypt(decrypted)
	require.NoError(t, err)
	require.False(t, rotatedCipher.NeedsRewrap(rewrapped))
}

func TestProviderConfigCipherReadsLegacyPlaintextAndCiphertext(t *testing.T) {
	legacyKey := providerCipherTestKey('l')
	cipher, err := NewProviderConfigCipher(providerCipherTestKey('c'), nil, legacyKey)
	require.NoError(t, err)

	plaintextJSON := `{"privateKey":"legacy-secret"}`
	got, err := cipher.Decrypt(plaintextJSON)
	require.NoError(t, err)
	require.JSONEq(t, plaintextJSON, string(got))

	//nolint:staticcheck // exercising the supported legacy read path
	legacyCiphertext, err := Encrypt(plaintextJSON, legacyKey)
	require.NoError(t, err)
	got, err = cipher.Decrypt(legacyCiphertext)
	require.NoError(t, err)
	require.JSONEq(t, plaintextJSON, string(got))
	require.True(t, cipher.NeedsRewrap(legacyCiphertext))
}

func TestProviderConfigCipherFailsClosed(t *testing.T) {
	cipher, err := NewProviderConfigCipher(providerCipherTestKey('a'), nil, nil)
	require.NoError(t, err)
	stored, err := cipher.Encrypt([]byte(`{"privateKey":"secret"}`))
	require.NoError(t, err)

	wrongCipher, err := NewProviderConfigCipher(providerCipherTestKey('z'), nil, nil)
	require.NoError(t, err)
	_, err = wrongCipher.Decrypt(stored)
	require.Error(t, err)

	missingKeyCipher, err := NewProviderConfigCipher(nil, nil, nil)
	require.NoError(t, err)
	_, err = missingKeyCipher.Encrypt([]byte(`{"privateKey":"secret"}`))
	require.ErrorContains(t, err, "not configured")
	_, err = missingKeyCipher.Decrypt(stored)
	require.ErrorContains(t, err, "not configured")

	_, err = cipher.Decrypt("v2:unknown:bad:bad:bad")
	require.ErrorContains(t, err, "unavailable")
	_, err = cipher.Decrypt("not-json-and-not-ciphertext")
	require.ErrorContains(t, err, "unrecognized")
}

func TestProviderConfigCipherRejectsBadKeyLengths(t *testing.T) {
	_, err := NewProviderConfigCipher([]byte("short"), nil, nil)
	require.ErrorContains(t, err, "must be 32 bytes")
	_, err = NewProviderConfigCipher(providerCipherTestKey('a'), nil, []byte("short"))
	require.ErrorContains(t, err, "must be 32 bytes")
	_, err = NewProviderConfigCipher(nil, providerCipherTestKey('b'), nil)
	require.ErrorContains(t, err, "requires a current key")
}
