package static_proxy

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

const secretVersionPrefix = "v1:"

// SecretBox encrypts static proxy passwords and binding credentials using a
// domain-separated AES-256-GCM key derived from the panel's JWT secret.
type SecretBox struct {
	key []byte
}

// NewSecretBox derives a dedicated encryption key from jwtSecret.
func NewSecretBox(jwtSecret string) (*SecretBox, error) {
	if strings.TrimSpace(jwtSecret) == "" {
		return nil, errors.New("secret is empty")
	}
	mac := hmac.New(sha256.New, []byte(jwtSecret))
	_, _ = mac.Write([]byte("flyx:static-proxy:aes-256-gcm:v1"))
	return &SecretBox{key: mac.Sum(nil)}, nil
}

// Encrypt encrypts plaintext into a versioned base64 string. Empty plaintext
// returns an empty string so optional credentials remain distinguishable.
func (b *SecretBox) Encrypt(plain string) (string, error) {
	if plain == "" {
		return "", nil
	}
	if b == nil || len(b.key) != 32 {
		return "", errors.New("secret box not initialized")
	}
	block, err := aes.NewCipher(b.key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	sealed := gcm.Seal(nil, nonce, []byte(plain), nil)
	raw := append(nonce, sealed...)
	return secretVersionPrefix + base64.StdEncoding.EncodeToString(raw), nil
}

// Decrypt decrypts a versioned ciphertext produced by Encrypt.
func (b *SecretBox) Decrypt(ciphertext string) (string, error) {
	if ciphertext == "" {
		return "", nil
	}
	if b == nil || len(b.key) != 32 {
		return "", errors.New("secret box not initialized")
	}
	if !strings.HasPrefix(ciphertext, secretVersionPrefix) {
		return "", errors.New("unsupported ciphertext version")
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(ciphertext, secretVersionPrefix))
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(b.key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	nonceSize := gcm.NonceSize()
	if len(raw) < nonceSize {
		return "", errors.New("ciphertext too short")
	}
	plain, err := gcm.Open(nil, raw[:nonceSize], raw[nonceSize:], nil)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

// DeriveSubscriptionCredential derives a deterministic UUID and password for a
// (binding, subscription) pair so revoking or resetting one subscription never
// disturbs other subscriptions or standalone export tokens on the same binding.
func DeriveSubscriptionCredential(bindingSecret string, subID int64, subUUID, subPassword string) (string, string) {
	uMac := hmac.New(sha256.New, []byte(bindingSecret))
	fmt.Fprintf(uMac, "flyx:spb:sub:%d:uuid:%s:%s", subID, subUUID, subPassword)
	uSum := uMac.Sum(nil)
	var b [16]byte
	copy(b[:], uSum[:16])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	derivedUUID := fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])

	pMac := hmac.New(sha256.New, []byte(bindingSecret))
	fmt.Fprintf(pMac, "flyx:spb:sub:%d:pass:%s:%s", subID, subUUID, subPassword)
	derivedPass := base64.RawURLEncoding.EncodeToString(pMac.Sum(nil)[:24])
	return derivedUUID, derivedPass
}

// HashExportToken hashes a standalone subscription token using SHA-256 hex.
func HashExportToken(token string) string {
	sum := sha256.Sum256([]byte("flyx:static-proxy-export:" + strings.TrimSpace(token)))
	return hex.EncodeToString(sum[:])
}

// NewExportToken generates a random 32-char hex token.
func NewExportToken() (string, error) {
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

// ConstantTimeEqual compares two strings in constant time when lengths match.
func ConstantTimeEqual(a, b string) bool {
	if len(a) != len(b) {
		return false
	}
	var diff byte
	for i := 0; i < len(a); i++ {
		diff |= a[i] ^ b[i]
	}
	return diff == 0
}

// SanitizeMessage removes any sensitive proxy hosts, ports, usernames, or
// passwords from diagnostic/error messages before persisting or returning them.
func SanitizeMessage(msg string, sensitive ...string) string {
	out := strings.TrimSpace(msg)
	if out == "" {
		return ""
	}
	for _, s := range sensitive {
		if s == "" {
			continue
		}
		out = strings.ReplaceAll(out, s, "***")
	}
	return out
}
