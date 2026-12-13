package payment

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"strings"
)

const (
	providerConfigCipherPrefix = "v2"
	providerConfigCipherAAD    = "sub2api:payment-provider-config:v2"
)

// ProviderConfigCipher encrypts provider credentials with versioned
// AES-256-GCM envelopes. The clear key ID allows key rotation without exposing
// key material, while the associated data binds ciphertext to this purpose.
type ProviderConfigCipher struct {
	current   []byte
	previous  []byte
	legacy    []byte
	currentID string
	keys      map[string][]byte
}

func NewProviderConfigCipher(current, previous, legacy []byte) (*ProviderConfigCipher, error) {
	for name, key := range map[string][]byte{
		"current": current, "previous": previous, "legacy": legacy,
	} {
		if len(key) != 0 && len(key) != AES256KeySize {
			return nil, fmt.Errorf("%s payment provider encryption key must be %d bytes", name, AES256KeySize)
		}
	}
	if len(current) == 0 && len(previous) != 0 {
		return nil, fmt.Errorf("previous payment provider encryption key requires a current key")
	}

	c := &ProviderConfigCipher{
		current:  append([]byte(nil), current...),
		previous: append([]byte(nil), previous...),
		legacy:   append([]byte(nil), legacy...),
		keys:     make(map[string][]byte, 2),
	}
	if len(current) != 0 {
		c.currentID = providerConfigKeyID(current)
		c.keys[c.currentID] = c.current
	}
	if len(previous) != 0 {
		c.keys[providerConfigKeyID(previous)] = c.previous
	}
	return c, nil
}

func (c *ProviderConfigCipher) Configured() bool {
	return c != nil && len(c.current) == AES256KeySize
}

func (c *ProviderConfigCipher) Encrypt(plaintext []byte) (string, error) {
	if !c.Configured() {
		return "", fmt.Errorf("payment provider encryption key is not configured")
	}
	block, err := aes.NewCipher(c.current)
	if err != nil {
		return "", fmt.Errorf("create payment provider cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", fmt.Errorf("create payment provider GCM: %w", err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return "", fmt.Errorf("generate payment provider nonce: %w", err)
	}
	sealed := gcm.Seal(nil, nonce, plaintext, []byte(providerConfigCipherAAD))
	tagSize := gcm.Overhead()
	ciphertext := sealed[:len(sealed)-tagSize]
	tag := sealed[len(sealed)-tagSize:]
	return strings.Join([]string{
		providerConfigCipherPrefix,
		c.currentID,
		base64.RawStdEncoding.EncodeToString(nonce),
		base64.RawStdEncoding.EncodeToString(tag),
		base64.RawStdEncoding.EncodeToString(ciphertext),
	}, ":"), nil
}

// Decrypt accepts versioned ciphertext, legacy plaintext JSON, and the old
// unversioned iv:tag:ciphertext format. Unknown, corrupt, or wrong-key data is
// returned as an error and is never silently treated as an empty config.
func (c *ProviderConfigCipher) Decrypt(stored string) ([]byte, error) {
	if stored == "" {
		return nil, nil
	}
	if json.Valid([]byte(stored)) {
		return []byte(stored), nil
	}
	if strings.HasPrefix(stored, providerConfigCipherPrefix+":") {
		if c == nil {
			return nil, fmt.Errorf("payment provider encryption key is not configured")
		}
		if len(c.keys) == 0 {
			return nil, fmt.Errorf("payment provider encryption key is not configured")
		}
		parts := strings.SplitN(stored, ":", 5)
		if len(parts) != 5 {
			return nil, fmt.Errorf("invalid versioned payment provider ciphertext")
		}
		key := c.keys[parts[1]]
		if len(key) == 0 {
			return nil, fmt.Errorf("payment provider encryption key ID %s is unavailable", parts[1])
		}
		return providerConfigDecryptParts(key, parts[2], parts[3], parts[4])
	}

	parts := strings.SplitN(stored, ":", 3)
	if len(parts) == 3 && c != nil && len(c.legacy) == AES256KeySize {
		plaintext, err := Decrypt(stored, c.legacy)
		if err != nil {
			return nil, fmt.Errorf("decrypt legacy payment provider config: %w", err)
		}
		return []byte(plaintext), nil
	}
	return nil, fmt.Errorf("unrecognized payment provider config storage format")
}

func (c *ProviderConfigCipher) NeedsRewrap(stored string) bool {
	return stored != "" && !strings.HasPrefix(stored, providerConfigCipherPrefix+":"+c.currentID+":")
}

func providerConfigKeyID(key []byte) string {
	sum := sha256.Sum256(key)
	return hex.EncodeToString(sum[:8])
}

func providerConfigDecryptParts(key []byte, nonceB64, tagB64, ciphertextB64 string) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("create payment provider cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("create payment provider GCM: %w", err)
	}
	nonce, err := base64.RawStdEncoding.DecodeString(nonceB64)
	if err != nil {
		return nil, fmt.Errorf("decode payment provider nonce: %w", err)
	}
	tag, err := base64.RawStdEncoding.DecodeString(tagB64)
	if err != nil {
		return nil, fmt.Errorf("decode payment provider tag: %w", err)
	}
	ciphertext, err := base64.RawStdEncoding.DecodeString(ciphertextB64)
	if err != nil {
		return nil, fmt.Errorf("decode payment provider ciphertext: %w", err)
	}
	sealed := append(ciphertext, tag...)
	plaintext, err := gcm.Open(nil, nonce, sealed, []byte(providerConfigCipherAAD))
	if err != nil {
		return nil, fmt.Errorf("decrypt payment provider config: %w", err)
	}
	return plaintext, nil
}
